#!/usr/bin/env bash
set -euo pipefail

APP_DIR="$HOME/Library/Application Support/hdmi-wake-guard"
PLIST_DEST="$HOME/Library/LaunchAgents/com.hdmi-wake-guard.agent.plist"
UID_NUM="$(id -u)"

launchctl bootout "gui/$UID_NUM/com.hdmi-wake-guard.agent" 2>/dev/null || true
rm -f "$PLIST_DEST"
rm -rf "$APP_DIR"

echo "Unloaded and removed com.hdmi-wake-guard.agent."
