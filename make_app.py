#!/usr/bin/env python3
"""gcnative: builds a native Mac app from a GameCube disc image, with ModernGekko-Template.

  python3 -I make_app.py "<path>/<Game>.iso" [--out <folder>] [--title "<name>"]

Recompiles the disc's main.dol with DolRecomp (the template's `make recompile`), then packs
"<Title>.app" next to the ISO (or into --out). The title, game ID and icon come from the disc.

Bundle layout:
  Contents/MacOS/Launcher            the settings window (launcher/Launcher.swift), CFBundleExecutable
  Contents/MacOS/<Title>             ModernGekko's moderngekko-run (named after the game for the Dock)
  Contents/Frameworks/*.dylib        the Homebrew libraries the runner links, rewired to @rpath
  Contents/Resources/game            the extracted disc (APFS clone: no extra disk space)
  Contents/Resources/Sys             Dolphin's data folder (fonts etc.)
  Contents/Resources/g<ID>_recomp.dylib, launcher.json, GCPadNew.ini, AppIcon.icns
Info.plist carries GCNGameID, GCNTitle, GCNRunner, GCNModule for the launcher.
"""
import argparse
import os
import plistlib
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import zlib
from pathlib import Path

HERE = Path(__file__).resolve().parent
LAUNCHER_SRC = HERE / "launcher"
TEMPLATE = Path(os.environ.get("GCN_TEMPLATE", HERE / "ModernGekko-Template")).resolve()
MODERNGEKKO = TEMPLATE / "lib" / "ModernGekko"
RUNNER = MODERNGEKKO / "build" / "moderngekko-run"
SDL_INCLUDE = MODERNGEKKO / "vendor" / "dolphin" / "Externals" / "SDL" / "SDL" / "include"
SDL_LIB = MODERNGEKKO / "build" / "vendor" / "dolphin" / "Externals" / "SDL" / "SDL"
SDL_FRAMEWORKS = ("AppKit", "AudioToolbox", "AVFoundation", "Carbon", "CoreAudio", "CoreFoundation", "CoreHaptics",
                  "CoreMedia", "CoreVideo", "ForceFeedback", "Foundation", "GameController", "IOKit", "Metal",
                  "QuartzCore", "UniformTypeIdentifiers")
MACOS_TARGET = "27.0"
SYSTEM_PREFIXES = ("/System/", "/usr/lib/")
GC_MAGIC, WII_MAGIC = 0xC2339F3D, 0x5D1C9EA3


def fail(msg):
    sys.exit(f"[RED] {msg}")


def run(*cmd, cwd=None):
    subprocess.run(cmd, check=True, cwd=cwd)


# --- Disc -----------------------------------------------------------------------------------------

def read_disc_header(iso):
    with open(iso, "rb") as f:
        h = f.read(0x60)
    if len(h) < 0x60:
        fail(f"{iso.name} is too small to be a disc image")
    if struct.unpack_from(">I", h, 0x18)[0] == WII_MAGIC:
        fail(f"{iso.name} is a Wii disc; gcnative builds GameCube games only")
    if struct.unpack_from(">I", h, 0x1C)[0] != GC_MAGIC:
        fail(f"{iso.name} is not an uncompressed GameCube disc image (.iso/.gcm). Convert RVZ/CISO/NKit to ISO first")
    game_id = h[0:6].decode("ascii", "replace")
    if not re.fullmatch(r"[A-Z0-9]{6}", game_id):
        fail(f"{iso.name} has an unreadable game ID {game_id!r}")
    name = h[0x20:0x60].split(b"\0")[0].decode("latin-1").strip()
    return game_id, name


def template_slug(iso):
    """The folder name ModernGekko-Template's Makefile derives from the ISO filename."""
    stem = re.sub(r"\.[Ii][Ss][Oo]$", "", iso.name)
    return re.sub(r"[^A-Za-z0-9]+", "-", stem).strip("-")


def banner_title(bnr, game_id):
    """The banner's long name (first language for BNR2), or None."""
    if not bnr.exists():
        return None
    data = bnr.read_bytes()
    if data[:3] != b"BNR" or len(data) < 0x1820 + 0xC0:
        return None
    encoding = "shift_jis" if game_id[3] == "J" else "latin-1"

    def field(off, size):
        return data[off:off + size].split(b"\0")[0].decode(encoding, "replace").replace("\n", " ").strip()

    long_name, short_name = field(0x1820 + 0x40, 0x40), field(0x1820, 0x20)
    return " ".join((long_name or short_name).split()) or None


# --- Recompile ------------------------------------------------------------------------------------

def recompile(iso):
    """The template builds its tools if needed, extracts the disc and builds the native module."""
    run("make", "recompile", f"ISO={iso}", cwd=TEMPLATE)


def module_for(game_id):
    found = sorted((TEMPLATE / "build" / "modules" / game_id).glob(f"*/g{game_id}_recomp.dylib"),
                   key=lambda p: p.stat().st_mtime)
    if not found:
        fail(f"the recompile produced no module for {game_id}; see the make output above")
    return found[-1]


# --- Launcher and libraries -----------------------------------------------------------------------

def build_launcher(out):
    """The launcher links the same static SDL3 as the runner, to list gamepads under Dolphin's names."""
    cmd = ["swiftc", "-O", "-target", f"arm64-apple-macos{MACOS_TARGET}", "-o", str(out),
           "-import-objc-header", str(LAUNCHER_SRC / "SDLBridge.h"), "-Xcc", f"-I{SDL_INCLUDE}",
           "-L", str(SDL_LIB), "-lSDL3", str(LAUNCHER_SRC / "Launcher.swift")]
    for fw in SDL_FRAMEWORKS:
        cmd += ["-framework", fw]
    run(*cmd)


def linked_libs(binary):
    out = subprocess.run(["otool", "-L", str(binary)], check=True, capture_output=True, text=True).stdout
    return [line.strip().split(" (")[0] for line in out.splitlines()[1:] if line.strip()]


def rpaths(binary):
    out = subprocess.run(["otool", "-l", str(binary)], check=True, capture_output=True, text=True).stdout.splitlines()
    return [out[i + 2].split()[1] for i, line in enumerate(out) if "LC_RPATH" in line]


def resolve(dep, owner):
    """The real file a non-system dependency of `owner` names, or None for system libraries."""
    if dep.startswith(SYSTEM_PREFIXES):
        return None
    if dep.startswith("@rpath/"):
        for rp in rpaths(owner):
            candidate = Path(rp.replace("@loader_path", str(owner.parent))) / dep[len("@rpath/"):]
            if candidate.exists():
                return candidate.resolve()
        return None
    if dep.startswith("@loader_path/"):
        return (owner.parent / dep[len("@loader_path/"):]).resolve()
    if dep.startswith("/"):
        return Path(dep).resolve()
    return None


def bundle_libs(runner, frameworks):
    """Copies every non-system library the runner needs (recursively) and points all references at @rpath."""
    frameworks.mkdir(parents=True, exist_ok=True)
    copied = {}   # real source path -> bundled name
    queue = [runner]
    while queue:
        binary = queue.pop()
        for dep in linked_libs(binary):
            src = resolve(dep, binary)
            if src is None or src.name == binary.name:
                continue
            name = Path(dep).name
            if src not in copied:
                dst = frameworks / name
                shutil.copy2(src, dst)
                os.chmod(dst, 0o755)
                run("install_name_tool", "-id", f"@rpath/{name}", str(dst))
                copied[src] = name
                queue.append(dst)
            if dep != f"@rpath/{name}":
                run("install_name_tool", "-change", dep, f"@rpath/{name}", str(binary))
    for lib in frameworks.glob("*.dylib"):
        if "@loader_path" not in rpaths(lib):
            run("install_name_tool", "-add_rpath", "@loader_path", str(lib))
    run("install_name_tool", "-add_rpath", "@executable_path/../Frameworks", str(runner))
    return sorted(copied.values())


# --- Icon from the disc banner (opening.bnr: 96x32 RGB5A3 in 4x4 tiles at 0x20) -------------------

def banner_pixels(bnr):
    data = bnr.read_bytes()[0x20:0x20 + 96 * 32 * 2]
    px = [[(0, 0, 0, 0)] * 96 for _ in range(32)]
    i = 0
    for ty in range(0, 32, 4):
        for tx in range(0, 96, 4):
            for y in range(4):
                for x in range(4):
                    v = struct.unpack_from(">H", data, i)[0]
                    i += 2
                    if v & 0x8000:
                        r, g, b = (((v >> s) & 31) * 255 // 31 for s in (10, 5, 0))
                        a = 255
                    else:
                        a = ((v >> 12) & 7) * 255 // 7
                        r, g, b = (((v >> s) & 15) * 17 for s in (8, 4, 0))
                    px[ty + y][tx + x] = (r, g, b, a)
    return px


def write_png(path, width, height, rows):
    raw = b"".join(b"\0" + bytes(c for p in row for c in p) for row in rows)

    def chunk(kind, body):
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))

    path.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0))
                     + chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b""))


def make_icon(bnr, icns):
    """A 1024px dark rounded square with the banner scaled 10x (nearest neighbour) across its middle."""
    size, scale, radius = 1024, 10, 200
    banner = banner_pixels(bnr) if bnr.exists() else [[(0, 0, 0, 0)] * 96 for _ in range(32)]
    bw, bh = 96 * scale, 32 * scale
    ox, oy = (size - bw) // 2, (size - bh) // 2
    rows = []
    for y in range(size):
        row = []
        for x in range(size):
            dx = max(radius - x, x - (size - 1 - radius), 0)
            dy = max(radius - y, y - (size - 1 - radius), 0)
            inside = dx * dx + dy * dy <= radius * radius
            pixel = (22, 24, 38, 255) if inside else (0, 0, 0, 0)
            if inside and ox <= x < ox + bw and oy <= y < oy + bh:
                r, g, b, a = banner[(y - oy) // scale][(x - ox) // scale]
                pixel = tuple((c * a + d * (255 - a)) // 255 for c, d in zip((r, g, b), pixel[:3])) + (255,)
            row.append(pixel)
        rows.append(row)
    with tempfile.TemporaryDirectory() as tmp:
        iconset = Path(tmp) / "AppIcon.iconset"
        iconset.mkdir()
        master = Path(tmp) / "master.png"
        write_png(master, size, size, rows)
        for px in (16, 32, 128, 256, 512):
            for mult, suffix in ((1, ""), (2, "@2x")):
                subprocess.run(["sips", "-z", str(px * mult), str(px * mult), str(master),
                                "--out", str(iconset / f"icon_{px}x{px}{suffix}.png")],
                               check=True, capture_output=True)
        run("iconutil", "-c", "icns", str(iconset), "-o", str(icns))


# --- App ------------------------------------------------------------------------------------------

def file_safe(title):
    return " ".join(title.replace(":", " -").replace("/", "-").split())


def main():
    ap = argparse.ArgumentParser(description="Build a native Mac app from a GameCube disc image.")
    ap.add_argument("iso", type=Path)
    ap.add_argument("--out", type=Path, help="folder for the app (default: the ISO's folder)")
    ap.add_argument("--title", help="the game's name (default: the disc banner's)")
    args = ap.parse_args()

    iso = args.iso.expanduser().resolve()
    if not iso.is_file():
        fail(f"no disc image at {iso}")
    if not (TEMPLATE / "Makefile").exists():
        fail(f"ModernGekko-Template not found at {TEMPLATE} (set GCN_TEMPLATE or run gcnative-build.sh)")
    game_id, header_name = read_disc_header(iso)
    out_dir = (args.out.expanduser().resolve() if args.out else iso.parent)
    print(f"[gcnative] {iso.name}: {game_id} ({header_name})", flush=True)

    print("[gcnative] recompiling (first time per game: extract + DolRecomp + native module)…", flush=True)
    recompile(iso)
    extracted = TEMPLATE / "extracted" / template_slug(iso)
    if not (extracted / "sys" / "main.dol").exists():
        fail(f"the template did not extract the disc to {extracted}")
    module = module_for(game_id)
    bnr = extracted / "files" / "opening.bnr"
    title = args.title or banner_title(bnr, game_id) or header_name.title() or game_id
    app_name = file_safe(title)
    runner_name = app_name
    module_name = f"g{game_id}_recomp.dylib"

    staging = TEMPLATE / "build" / "gcnative-staging" / f"{game_id}.app"
    shutil.rmtree(staging, ignore_errors=True)
    macos, res = staging / "Contents" / "MacOS", staging / "Contents" / "Resources"
    macos.mkdir(parents=True)
    res.mkdir()

    print(f"[gcnative] packing {app_name}.app…", flush=True)
    build_launcher(macos / "Launcher")
    runner = macos / runner_name
    shutil.copy2(RUNNER, runner)
    libs = bundle_libs(runner, staging / "Contents" / "Frameworks")
    shutil.copy2(module, res / module_name)
    for name in ("launcher.json", "GCPadNew.ini"):
        shutil.copy2(LAUNCHER_SRC / name, res / name)
    shutil.copytree(RUNNER.parent / "Sys", res / "Sys")   # Dolphin looks in <bundle>/Contents/Resources/Sys
    run("cp", "-cR", str(extracted), str(res / "game"))   # APFS clone
    make_icon(bnr, res / "AppIcon.icns")

    with open(staging / "Contents" / "Info.plist", "wb") as f:
        plistlib.dump({
            "CFBundleName": app_name[:15],
            "CFBundleDisplayName": title,
            "CFBundleIdentifier": f"local.gcnative.{game_id.lower()}",
            "CFBundleExecutable": "Launcher",
            "CFBundleIconFile": "AppIcon",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "1",
            "LSMinimumSystemVersion": MACOS_TARGET,
            "LSApplicationCategoryType": "public.app-category.games",
            "NSHighResolutionCapable": True,
            "GCNGameID": game_id,
            "GCNTitle": title,
            "GCNRunner": runner_name,
            "GCNModule": module_name,
            "GCNModuleBuild": module.parent.name,
        }, f)

    for item in [*(staging / "Contents" / "Frameworks").glob("*.dylib"), res / module_name, runner, staging]:
        run("codesign", "--force", "-s", "-", str(item))
    run("codesign", "--verify", "--deep", "--strict", str(staging))

    out_dir.mkdir(parents=True, exist_ok=True)
    app = out_dir / f"{app_name}.app"
    if app.exists():
        trashed = Path.home() / ".Trash" / f"{app_name} (old {os.getpid()}).app"
        shutil.move(str(app), str(trashed))
        print("[gcnative] previous app moved to the Trash", flush=True)
    shutil.move(str(staging), str(app))
    print(f"[gcnative] built {app}")
    print(f"[gcnative] {len(libs)} bundled libraries; saves in ~/Library/Application Support/GCNative/{game_id}")


if __name__ == "__main__":
    main()
