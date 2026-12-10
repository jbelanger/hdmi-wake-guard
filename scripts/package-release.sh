#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_BUNDLE="$REPO_DIR/build/HDMI Wake Guard.app"
NOTARY_PROFILE="${NOTARY_PROFILE:-hdmi-wake-guard-notary}"

# 1. Build universal .app bundle
"$REPO_DIR/scripts/build-app.sh"

VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP_BUNDLE/Contents/Info.plist")"
ZIP_PATH="$REPO_DIR/build/HDMI-Wake-Guard-${VERSION}.zip"

# 2. Locate Developer ID Application signing identity
IDENTITY="${SIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
  IDENTITY="$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application:[^"]*\)".*/\1/p' | head -n 1 || true)"
fi

if [[ -z "$IDENTITY" ]]; then
  echo "ERROR: No 'Developer ID Application' certificate found in Keychain." >&2
  echo "Create one in Xcode -> Settings -> Accounts -> Manage Certificates -> '+' -> Developer ID Application," >&2
  echo "or pass SIGN_IDENTITY=\"Developer ID Application: ...\"." >&2
  exit 1
fi

echo "Signing with: $IDENTITY"
codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP_BUNDLE"
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"

# 3. Package for Apple notarization
rm -f "$ZIP_PATH"
ditto -c -k --keepParent "$APP_BUNDLE" "$ZIP_PATH"

if [[ "${SKIP_NOTARIZE:-0}" == "1" ]]; then
  echo "SKIP_NOTARIZE=1 set; skipping notarization."
  echo "Signed zip: $ZIP_PATH"
  exit 0
fi

# 4. Submit to Apple Notary Service, staple ticket, and re-zip stapled app
echo "Submitting $ZIP_PATH for notarization (keychain profile: $NOTARY_PROFILE)..."
xcrun notarytool submit "$ZIP_PATH" --keychain-profile "$NOTARY_PROFILE" --wait

echo "Stapling notarization ticket..."
xcrun stapler staple "$APP_BUNDLE"
xcrun stapler validate "$APP_BUNDLE"

rm -f "$ZIP_PATH"
ditto -c -k --keepParent "$APP_BUNDLE" "$ZIP_PATH"

echo "Verifying Gatekeeper assessment..."
spctl -a -t exec -vv "$APP_BUNDLE"

echo ""
echo "Ready for GitHub Release:"
echo "  App : $APP_BUNDLE"
echo "  Zip : $ZIP_PATH"
shasum -a 256 "$ZIP_PATH"
