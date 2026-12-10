#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="$HOME/Library/Application Support/hdmi-wake-guard"
BIN_DEST="$APP_DIR/hdmi-wake-guard"
PLIST_DEST="$HOME/Library/LaunchAgents/com.hdmi-wake-guard.agent.plist"
LOG_DIR="$HOME/Library/Logs"
UID_NUM="$(id -u)"

if [[ ! -x "$REPO_DIR/build/hdmi-wake-guard" ]]; then
  echo "Building hdmi-wake-guard..."
  make -C "$REPO_DIR" build
fi

mkdir -p "$APP_DIR" "$HOME/Library/LaunchAgents" "$LOG_DIR"
cp "$REPO_DIR/build/hdmi-wake-guard" "$BIN_DEST"
chmod +x "$BIN_DEST"

cat > "$PLIST_DEST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.hdmi-wake-guard.agent</string>
    <key>ProgramArguments</key>
    <array>
        <string>$BIN_DEST</string>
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
    <key>LimitLoadToSessionType</key>
    <string>Aqua</string>
    <key>StandardOutPath</key>
    <string>$LOG_DIR/hdmi-wake-guard.stdout.log</string>
    <key>StandardErrorPath</key>
    <string>$LOG_DIR/hdmi-wake-guard.stderr.log</string>
</dict>
</plist>
EOF

if launchctl print "gui/$UID_NUM/com.hdmi-wake-guard.agent" >/dev/null 2>&1; then
  launchctl bootout "gui/$UID_NUM/com.hdmi-wake-guard.agent" 2>/dev/null || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    launchctl print "gui/$UID_NUM/com.hdmi-wake-guard.agent" >/dev/null 2>&1 || break
    sleep 0.2
  done
fi
launchctl bootstrap "gui/$UID_NUM" "$PLIST_DEST"

echo "Installed and started com.hdmi-wake-guard.agent"
echo "Binary : $BIN_DEST"
echo "Log    : $LOG_DIR/hdmi-wake-guard.log"
