#!/bin/zsh
# gcnative-build.sh: builds a native Mac app for each GameCube or Wii disc image given.
#
#   ~/Downloads/gcnative/gcnative-build.sh "<folder>/<Game>.iso" [more .iso/.gcm/.wbfs files or folders…]
#
# A folder argument builds every .iso/.gcm/.wbfs directly inside it. Each app is written next to its ISO.
# Checks the Xcode command line tools and the Homebrew build tools, clones ModernGekko-Template if it
# is missing (GCN_TEMPLATE overrides its location), applies gcnative's patches to ModernGekko and its Dolphin, builds
# its tools, then runs make_app.py per disc. Output is also saved to gcnative/logs/<time>/<ISO name>.log.
set -euo pipefail

GCN="${0:A:h}"
TEMPLATE="${GCN_TEMPLATE:-$GCN/ModernGekko-Template}"
DOLPHIN="$TEMPLATE/lib/ModernGekko/vendor/dolphin"

if (( $# == 0 )); then
  sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'
  exit 1
fi

isos=()
for arg in "$@"; do
  if [[ -d "$arg" ]]; then
    isos+=("$arg"/*.(iso|ISO|gcm|GCM|wbfs|WBFS)(N))
  elif [[ -f "$arg" ]]; then
    isos+=("$arg")
  else
    print -u2 "[RED] not found: $arg"
    exit 1
  fi
done
(( ${#isos} )) || { print -u2 "[RED] no .iso, .gcm or .wbfs files found"; exit 1; }

command -v swiftc >/dev/null || { print -u2 "[RED] needs the Xcode command line tools: xcode-select --install"; exit 1; }
command -v brew >/dev/null || { print -u2 "[RED] needs Homebrew: https://brew.sh"; exit 1; }
for tool in cmake ninja pkg-config; do
  command -v "$tool" >/dev/null || brew install "$tool"
done

if [[ ! -f "$TEMPLATE/Makefile" ]]; then
  print "[gcnative] cloning ModernGekko-Template into $TEMPLATE (a few hundred MB)…"
  git clone --recurse-submodules https://github.com/ExpansionPak/ModernGekko-Template.git "$TEMPLATE"
fi

for patch in "$GCN"/patches/*.patch(N); do
  case "${patch:t}" in
    dolphin-*) target="$DOLPHIN" ;;
    moderngekko-*) target="$TEMPLATE/lib/ModernGekko" ;;
    *) continue ;;
  esac
  if git -C "$target" apply --reverse --check "$patch" 2>/dev/null; then
    continue   # already applied
  fi
  git -C "$target" apply "$patch"
  print "[gcnative] applied ${patch:t}"
done

print "[gcnative] building the runtime (first time: 15-30 min)…"
make -C "$TEMPLATE" tools

logs="$GCN/logs/$(date +%Y-%m-%d_%H%M%S)"
mkdir -p "$logs"
failed=()
for iso in "${isos[@]}"; do
  print "\n[gcnative] === ${iso:t} ==="
  if ! python3 -I "$GCN/make_app.py" "$iso" 2>&1 | tee "$logs/${iso:t:r}.log"; then
    failed+=("${iso:t}")
  fi
done

if (( ${#failed} )); then
  print -u2 "\n[RED] failed: ${(j:, :)failed} (logs in $logs)"
  exit 1
fi
print "\n[gcnative] done (logs in $logs)"
