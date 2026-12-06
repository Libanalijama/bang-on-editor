#!/bin/zsh
# Builds Bang On Editor and packages it as ~/Applications/Bang On Editor.app.
# Build files go on the internal disk (the SSD is ExFAT, which bloats and litters build folders).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$HOME/Library/Caches/BangOnEditor/build"
APP="$HOME/Applications/Bang On Editor.app"
cd "$ROOT"
swift build -c release --scratch-path "$BUILD" --product BangOnEditor
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BUILD/release/BangOnEditor" "$APP/Contents/MacOS/BangOnEditor"
# The HyperFrames runtime, so graphics play live in the editor (fetched once with npx if missing).
RT=$(ls -t "$HOME"/.npm/_npx/*/node_modules/hyperframes/dist/hyperframe.runtime.iife.js 2>/dev/null | head -1 || true)
if [ -z "$RT" ]; then npx --yes hyperframes@0.9.67 --version >/dev/null 2>&1 || true
  RT=$(ls -t "$HOME"/.npm/_npx/*/node_modules/hyperframes/dist/hyperframe.runtime.iife.js 2>/dev/null | head -1 || true); fi
[ -n "$RT" ] && cp "$RT" "$APP/Contents/Resources/hyperframe.runtime.iife.js"
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Bang On Editor</string>
  <key>CFBundleDisplayName</key><string>Bang On Editor</string>
  <key>CFBundleIdentifier</key><string>com.bangon.editor</string>
  <key>CFBundleExecutable</key><string>BangOnEditor</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
# The editor's own one-shot sound effects, where the sound library looks for them.
SOUNDS="$HOME/Library/Application Support/BangOnEditor/Sounds"
mkdir -p "$SOUNDS" && rsync -a --exclude '._*' "$ROOT/Sounds/" "$SOUNDS/"
# Shotcraft motion cards (Apache-2.0), when a copy is on this Mac: SHOTCRAFT_SRC overrides where to find it.
SHOTCRAFT_SRC="${SHOTCRAFT_SRC:-$HOME/Documents/Codex/2026-12-03/i-x20/work/github-hypercut-studio/data/shotcraft}"
if [ -f "$SHOTCRAFT_SRC/catalog.json" ]; then
  mkdir -p "$HOME/Library/Application Support/BangOnEditor/Shotcraft"
  rsync -a --exclude '._*' --exclude '_legacy' "$SHOTCRAFT_SRC/" "$HOME/Library/Application Support/BangOnEditor/Shotcraft/"
fi
codesign --force --sign - "$APP" >/dev/null
echo "$APP"
