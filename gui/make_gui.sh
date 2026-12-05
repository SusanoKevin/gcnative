#!/bin/zsh
# make_gui.sh: builds gcnative.app, a window for gcnative-build.sh, into the gcnative folder.
#
#   ~/Downloads/gcnative/gui/make_gui.sh
#
# The app remembers where this gcnative folder is (Info.plist GCNRepo), so it can be moved to
# /Applications afterwards. Rebuild it if the gcnative folder moves.
set -euo pipefail

GUI="${0:A:h}"
REPO="${GUI:h}"
APP="$REPO/gcnative.app"
MACOS_TARGET="27.0"

command -v swiftc >/dev/null || { print -u2 "[RED] needs the Xcode command line tools: xcode-select --install"; exit 1; }

staging="$(mktemp -d)/gcnative.app"
mkdir -p "$staging/Contents/MacOS" "$staging/Contents/Resources"
swiftc -O -parse-as-library -target "arm64-apple-macos$MACOS_TARGET" \
  -o "$staging/Contents/MacOS/gcnative" "$GUI/Builder.swift"

cat > "$staging/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>gcnative</string>
  <key>CFBundleDisplayName</key><string>gcnative</string>
  <key>CFBundleIdentifier</key><string>local.gcnative.builder</string>
  <key>CFBundleExecutable</key><string>gcnative</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>$MACOS_TARGET</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>GCNRepo</key><string>${REPO//&/&amp;}</string>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key><string>GameCube or Wii disc image</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>CFBundleTypeExtensions</key><array><string>iso</string><string>gcm</string><string>wbfs</string></array>
    </dict>
    <dict>
      <key>CFBundleTypeName</key><string>Folder</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key><array><string>public.folder</string></array>
    </dict>
  </array>
</dict>
</plist>
EOF
plutil -lint -s "$staging/Contents/Info.plist"

codesign --force -s - "$staging"
if [[ -e "$APP" ]]; then
  mv "$APP" "$HOME/.Trash/gcnative (old $$).app"
fi
mv "$staging" "$APP"
print "[gcnative] built $APP"
