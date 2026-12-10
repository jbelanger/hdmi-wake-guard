#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="HDMI Wake Guard"
APP_BUNDLE="$REPO_DIR/build/${APP_NAME}.app"
MIN_MACOS="13.0"
SOURCES=(
  "$REPO_DIR/Sources/StormDetector.swift"
  "$REPO_DIR/Sources/RecoveryEngine.swift"
  "$REPO_DIR/Sources/AppDelegate.swift"
  "$REPO_DIR/Sources/main.swift"
)
FRAMEWORKS=(
  -framework Cocoa
  -framework Carbon
  -framework CoreGraphics
  -framework IOKit
  -framework ServiceManagement
)

mkdir -p "$REPO_DIR/build"

echo "Compiling universal binary (arm64 + x86_64, macOS ${MIN_MACOS}+)..."
swiftc -O -target "arm64-apple-macosx${MIN_MACOS}" "${FRAMEWORKS[@]}" "${SOURCES[@]}" -o "$REPO_DIR/build/hdmi-wake-guard-arm64"
swiftc -O -target "x86_64-apple-macosx${MIN_MACOS}" "${FRAMEWORKS[@]}" "${SOURCES[@]}" -o "$REPO_DIR/build/hdmi-wake-guard-x86_64"
lipo -create \
  "$REPO_DIR/build/hdmi-wake-guard-arm64" \
  "$REPO_DIR/build/hdmi-wake-guard-x86_64" \
  -output "$REPO_DIR/build/hdmi-wake-guard-universal"
rm -f "$REPO_DIR/build/hdmi-wake-guard-arm64" "$REPO_DIR/build/hdmi-wake-guard-x86_64"

rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

cp "$REPO_DIR/build/hdmi-wake-guard-universal" "$APP_BUNDLE/Contents/MacOS/hdmi-wake-guard"
chmod +x "$APP_BUNDLE/Contents/MacOS/hdmi-wake-guard"
rm -f "$REPO_DIR/build/hdmi-wake-guard-universal"

cp "$REPO_DIR/Resources/Info.plist" "$APP_BUNDLE/Contents/Info.plist"
if [[ -f "$REPO_DIR/Resources/AppIcon.icns" ]]; then
  cp "$REPO_DIR/Resources/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi

if [[ -n "${VERSION:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP_BUNDLE/Contents/Info.plist"
fi

echo "Built $APP_BUNDLE"
file "$APP_BUNDLE/Contents/MacOS/hdmi-wake-guard"
