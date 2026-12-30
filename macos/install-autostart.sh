#!/bin/zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC_APP="$ROOT_DIR/NotchFractalVisualizer.app"
DEST_DIR="$HOME/Applications"
DEST_APP="$DEST_DIR/NotchFractalVisualizer.app"
PLIST_DIR="$HOME/Library/LaunchAgents"
PLIST_PATH="$PLIST_DIR/com.notchfractal.app.plist"
UID_NUM="$(id -u)"

if [ ! -d "$SRC_APP" ]; then
  echo "NotchFractalVisualizer.app not found. Building first..."
  "$ROOT_DIR/build.sh"
fi

mkdir -p "$DEST_DIR" "$PLIST_DIR"

# Stop any previous instance cleanly before replacing the bundle
launchctl bootout "gui/$UID_NUM/com.notchfractal.app" 2>/dev/null || true
pkill -x NotchFractalVisualizer 2>/dev/null || true

rm -rf "$DEST_APP"
cp -R "$SRC_APP" "$DEST_APP"
codesign --force --deep --sign - --identifier com.notchfractal.app "$DEST_APP" >/dev/null 2>&1 || true

cat > "$PLIST_PATH" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.notchfractal.app</string>
    <key>ProgramArguments</key>
    <array>
        <string>$DEST_APP/Contents/MacOS/NotchFractalVisualizer</string>
        <string>--boring-companion</string>
        <string>--quiet</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <dict>
        <key>SuccessfulExit</key>
        <false/>
    </dict>
    <key>ProcessType</key>
    <string>Interactive</string>
</dict>
</plist>
EOF

launchctl bootstrap "gui/$UID_NUM" "$PLIST_PATH"
launchctl kickstart -k "gui/$UID_NUM/com.notchfractal.app" 2>/dev/null || true

echo "Installed: $DEST_APP"
echo "Auto-start LaunchAgent loaded: $PLIST_PATH"
echo "NotchFractalVisualizer will now wake automatically whenever BoringNotch is open."
