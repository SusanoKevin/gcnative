# gcnative

Turn a GameCube or Wii disc image you own into a native Mac app.

gcnative statically recompiles the game's code to native Apple Silicon code with
[DolRecomp](https://github.com/ExpansionPak/DolRecomp), runs it on the
[ModernGekko](https://github.com/ExpansionPak/ModernGekko) runtime (Dolphin's graphics, audio and
hardware support, with a Metal renderer), and packs everything into a double-clickable `.app` with a
settings window.

```
./gcnative-build.sh "~/Games/Some Game (USA).iso"
# -> ~/Games/Some Game.app
```

## Requirements

- An Apple Silicon Mac on macOS 27 or later
- Xcode command line tools (`xcode-select --install`)
- [Homebrew](https://brew.sh) (the script installs `cmake`, `ninja` and `pkg-config` if missing)
- About 5 GB free for the first build of the runtime

## Usage

```
git clone https://github.com/SusanoKevin/gcnative.git
cd gcnative
./gcnative-build.sh "/path/to/Game.iso"          # one disc
./gcnative-build.sh /path/to/folder               # every .iso / .gcm / .wbfs in a folder
```

Or use the window: build `gcnative.app` once with `./gui/make_gui.sh`, open it, drop disc images
or folders on it (or on its Dock icon) and press **Build**. It runs the same script, shows its output,
and offers to open each app it builds.

The first run clones [ModernGekko-Template](https://github.com/ExpansionPak/ModernGekko-Template)
into `gcnative/ModernGekko-Template` and builds the runtime (15 to 30 minutes). Each new game then
takes a few minutes; rebuilding a game is cached.

Each app is written next to its disc image and named from the disc's banner. Its icon is the banner
too (for Wii discs, the Wii menu icon). To build somewhere else or rename it, call the packer directly:

```
python3 -I make_app.py "/path/to/Game.iso" --out ~/Applications --title "My Title"
```

Set `GCN_TEMPLATE` to use a ModernGekko-Template checkout somewhere else.

## The app

Opening the app shows a settings window, then **Play** starts the game.

| Setting | Options |
|---|---|
| Graphics | Metal, OpenGL |
| Internal resolution | Native (480p) to 4K |
| Fullscreen, Aspect ratio, Widescreen hack | |
| Controller | Automatic (first connected gamepad plus keyboard), Keyboard only, Custom |
| Rumble, Sound | |
| Advanced | Anti-aliasing, texture filtering, VSync, FPS in title bar, disable fog, 24-bit color |

Turn off "Show this window at launch" to go straight into the game; hold Option while opening the
app to see the window again.

### Controls

| GameCube | Keyboard | Controller |
|---|---|---|
| A / B | X / Z | Bottom / right face button |
| X / Y | C / S | Left / top face button |
| Z | D | R1 / RB |
| Start | Return | Options / Menu |
| Control stick | Arrow keys (Left Shift = half tilt) | Left stick |
| C-stick | I J K L | Right stick |
| L / R | Q / W | L2 / R2 |
| D-pad | T F G H | D-pad |

Controller buttons are positional, so PlayStation, Xbox and Switch Pro controllers all use the same
layout. Choose **Custom** to keep your own edits to the mapping file.

### Files

| What | Where |
|---|---|
| Saves (memory card), settings files, controller mapping | `~/Library/Application Support/GCNative/<game ID>/` |
| Game output of the last run (and the one before) | `~/Library/Logs/GCNative/<game ID>.log` |

Command line options for the app's `Contents/MacOS/Launcher`: `--no-launcher` (or `GCN_LAUNCHER=0`)
starts the game without the window, `--launcher` forces the window, and `--list-controllers` prints
the connected gamepads under the names the game will see.

## How it works

1. `make recompile` in ModernGekko-Template extracts the disc, recompiles `main.dol` to C with
   DolRecomp, and compiles it into a native module (`g<ID>_recomp.dylib`).
2. `make_app.py` packs the launcher (`launcher/Launcher.swift`), the ModernGekko runner, the Homebrew
   libraries it links (rewired to load from inside the app), Dolphin's `Sys` data, the module and the
   extracted disc (an APFS clone, so it takes no extra space) into the app, and signs it ad hoc.
3. The launcher writes the runtime's `config.ini`, `GFX.ini` and `GCPadNew.ini` from your settings on
   every launch, then runs the game.

The settings window is generated from `launcher/launcher.json`: add a row there to expose another
Dolphin `GFX.ini` setting without touching the Swift code.

### Game settings

`gamesettings/<game ID>.ini` holds Dolphin game settings for a specific game, bundled into the app's
`Sys/GameSettings`. Radiant Dawn (`RFEE01.ini`) uses it to skip its idle loop (without that it runs at
about 30% speed) and to turn off the emulated Wii Remote so it plays with the GameCube controller.

### Patches

`gcnative-build.sh` applies a few small patches to ModernGekko and its bundled Dolphin:

- `dolphin-macos-key-beep.patch`: stops macOS playing its "invalid key" sound on every key press
  while the game reads the keyboard.
- `dolphin-macos-app-sys-dir.patch`: lets a runner inside an `.app` find Dolphin's `Sys` folder in
  `Contents/Resources/Sys` (without it the GameCube system fonts are missing).
- `dolphin-macos-quit-crash.patch`: makes Dock > Quit and logout shut the emulator down instead of
  crashing it.
- `dolphin-sdl-hotplug-poll.patch`: polls controllers every 10 ms; SDL's tight loop collapsed the
  frame rate with a gamepad connected.
- `dolphin-macos-retina.patch`: draws at the screen's full Retina resolution instead of stretching
  a half-resolution picture.
- `dolphin-shader-progress.patch`: while shaders are built at startup, shows how many are done and
  how many are left, from half a second in.
- `moderngekko-macos-fast-sha256.patch`: hashes the disc files with CommonCrypto, which cuts most of
  the startup wait.

## Limitations

- Wii games get the same GameCube controller mapping and no Wii Remote, so only Wii games that accept
  a GameCube controller play properly; Radiant Dawn is the one tested. A Wii game may also need its own
  idle-loop setting in `gamesettings` to run at full speed.
- Uncompressed `.iso` / `.gcm` / `.wbfs` only. Convert RVZ, CISO or NKit images first (for example with
  Dolphin's "Convert File").
- Whether a game works depends on DolRecomp and ModernGekko. Most of a game's code is recompiled
  ahead of time, but some games may still crash or misrender.
- Apps are signed ad hoc for your own Mac, not notarized for distribution.

## Legal

gcnative contains no game data and downloads none. Use disc images you dumped from games you own.
Do not share the apps it builds: they contain the game.

## Credits

gcnative is a thin packaging layer. All the hard work, recompiling GameCube code and running it
natively, is done by the [ExpansionPak](https://github.com/ExpansionPak) projects it builds on:

- **[DolRecomp](https://github.com/ExpansionPak/DolRecomp)** (the static recompiler),
  **[ModernGekko](https://github.com/ExpansionPak/ModernGekko)** (the runtime) and
  **[ModernGekko-Template](https://github.com/ExpansionPak/ModernGekko-Template)** (the build pipeline),
  created and led by **jw** ([siahisaforker](https://github.com/siahisaforker)), with
  [dougchansan](https://github.com/dougchansan), smallington ([dreamsailing59-ops](https://github.com/dreamsailing59-ops)),
  Marco Frank ([MrPoloGit](https://github.com/MrPoloGit)) and flaffy ([flafmg](https://github.com/flafmg)).
- ModernGekko's own credits: **Hyperway** (author), **Literally God / MrPoloGit** (the recomp template
  and macOS support that made gcnative possible), **SpecialK / aharonahdoot** (RecompCore, which
  ModernGekko references heavily) and the **Dolphin Team**.
- [Dolphin](https://dolphin-emu.org), the foundation of ModernGekko
- [SDL](https://libsdl.org) for gamepad support

If you like gcnative, star and support those projects first.

## License

GPL-3.0. See [LICENSE](LICENSE).
