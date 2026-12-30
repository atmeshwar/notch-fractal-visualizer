#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_BUNDLE="$ROOT_DIR/NotchFractalVisualizer.app"
MACOS_DIR="$APP_BUNDLE/Contents/MacOS"
RES_DIR="$APP_BUNDLE/Contents/Resources"

mkdir -p "$MACOS_DIR" "$RES_DIR"
cp "$ROOT_DIR/Info.plist" "$APP_BUNDLE/Contents/Info.plist"

echo "Compiling NotchFractalVisualizer (Swift + Metal, optimized)..."
swiftc \
  -O \
  -framework AppKit \
  -framework CoreAudio \
  -framework Accelerate \
  -framework CoreGraphics \
  -framework QuartzCore \
  -framework Metal \
  "$ROOT_DIR"/Sources/*.swift \
  -o "$MACOS_DIR/NotchFractalVisualizer"

# Ad-hoc sign with a stable bundle identifier so macOS audio capture permission persists across launches
codesign --force --deep --sign - --identifier com.notchfractal.app "$APP_BUNDLE" >/dev/null 2>&1 || true

echo "Built successfully: $APP_BUNDLE"
echo "Run directly:  \"$MACOS_DIR/NotchFractalVisualizer\""
echo "Or auto-start with BoringNotch:  ./install-autostart.sh"
