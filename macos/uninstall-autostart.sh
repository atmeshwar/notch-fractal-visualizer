#!/bin/zsh
set -euo pipefail

UID_NUM="$(id -u)"
PLIST_PATH="$HOME/Library/LaunchAgents/com.notchfractal.app.plist"

launchctl bootout "gui/$UID_NUM/com.notchfractal.app" 2>/dev/null || true
rm -f "$PLIST_PATH"
pkill -x NotchFractalVisualizer 2>/dev/null || true

echo "Removed NotchFractalVisualizer auto-start LaunchAgent."
