#!/bin/bash
# Build, sign with a local certificate, and install XKey.app + XKeyIM.app from this fork.
# Usage:
#   ./build_local.sh                      # Auto-picks first Apple Development cert (or override via CODESIGN_IDENTITY)
#   CODESIGN_IDENTITY=<SHA1> ./build_local.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

# Optional gitignored local overrides (e.g. CODESIGN_IDENTITY=<SHA-1>)
if [ -f ".env.local" ]; then
    # shellcheck disable=SC1091
    source ".env.local"
fi

# Auto-detect signing identity (override with CODESIGN_IDENTITY env var)
if [ -z "${CODESIGN_IDENTITY:-}" ]; then
    CODESIGN_IDENTITY=$(security find-identity -v -p codesigning | awk '/Apple Development:/ {print $2; exit}')
fi
if [ -z "${CODESIGN_IDENTITY:-}" ]; then
    echo "No 'Apple Development' signing identity found. Pass CODESIGN_IDENTITY=<SHA-1> or '-' for ad-hoc." >&2
    exit 1
fi

# Extract Team ID from certificate OU (empty for ad-hoc '-')
TEAM_ID=""
if [ "$CODESIGN_IDENTITY" != "-" ]; then
    TEAM_ID=$(security find-certificate -a -Z -p | awk -v sha="$CODESIGN_IDENTITY" '
        /SHA-1 hash:/ { match_cert = (tolower($NF) == tolower(sha)) }
        match_cert && /-----BEGIN CERTIFICATE-----/ { in_cert = 1 }
        in_cert { print }
        in_cert && /-----END CERTIFICATE-----/ { in_cert = 0; match_cert = 0 }
    ' | openssl x509 -noout -subject 2>/dev/null | sed -nE 's/.*OU=([A-Z0-9]+).*/\1/p')
fi

if [ -n "$TEAM_ID" ]; then
    APP_GROUP="${TEAM_ID}.com.codetay.inputmethod.XKey"
else
    APP_GROUP="7E6Z9B4F2H.com.codetay.inputmethod.XKey"
fi

echo "Building XKey + XKeyIM (Release)..."
echo "  Signing identity : $CODESIGN_IDENTITY"
echo "  Team ID          : ${TEAM_ID:-ad-hoc}"
echo "  App Group        : $APP_GROUP"

DERIVED_DATA="${DERIVED_DATA:-$SCRIPT_DIR/build}"

xcodebuild build -project XKey.xcodeproj -scheme XKeyIM -configuration Release \
    -derivedDataPath "$DERIVED_DATA" -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO -quiet
xcodebuild build -project XKey.xcodeproj -scheme XKey -configuration Release \
    -derivedDataPath "$DERIVED_DATA" -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO -quiet

PRODUCTS="$DERIVED_DATA/Build/Products/Release"
mkdir -p Release
rm -rf Release/XKey.app Release/XKeyIM.app
cp -R "$PRODUCTS/XKey.app" Release/XKey.app
cp -R "$PRODUCTS/XKeyIM.app" Release/XKeyIM.app
rm -rf "$PRODUCTS/XKey.app" "$PRODUCTS/XKeyIM.app"

# Bundle XKeyIM menu icon & display name
if [ -f "XKeyIM/MenuIcon.pdf" ]; then
    cp "XKeyIM/MenuIcon.pdf" "Release/XKeyIM.app/Contents/Resources/"
fi
/usr/libexec/PlistBuddy -c "Set :CFBundleName XKey" "Release/XKeyIM.app/Contents/Info.plist" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName XKey" "Release/XKeyIM.app/Contents/Info.plist" 2>/dev/null || true

# Strip embedded profile and restricted iCloud KVS entitlement (requires upstream provisioning profile)
rm -f Release/XKey.app/Contents/embedded.provisionprofile
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

XKEY_ENT="$TMP_DIR/xkey.entitlements"
XKEYIM_ENT="$TMP_DIR/xkeyim.entitlements"
sed "s/7E6Z9B4F2H\.com\.codetay\.inputmethod\.XKey/${APP_GROUP}/g" XKey/XKeyRelease.entitlements > "$XKEY_ENT"
/usr/libexec/PlistBuddy -c "Delete :com.apple.developer.ubiquity-kvstore-identifier" "$XKEY_ENT" 2>/dev/null || true
sed "s/7E6Z9B4F2H\.com\.codetay\.inputmethod\.XKey/${APP_GROUP}/g" XKeyIM/XKeyIMRelease.entitlements > "$XKEYIM_ENT"

# Sign Sparkle nested components
SPARKLE_FW="Release/XKey.app/Contents/Frameworks/Sparkle.framework/Versions/B"
for comp in \
    "$SPARKLE_FW/XPCServices/Installer.xpc" \
    "$SPARKLE_FW/XPCServices/Downloader.xpc" \
    "$SPARKLE_FW/Updater.app" \
    "$SPARKLE_FW/Autoupdate" \
    "Release/XKey.app/Contents/Frameworks/Sparkle.framework"; do
    [ -e "$comp" ] && codesign --force --sign "$CODESIGN_IDENTITY" "$comp"
done

# Sign XKeyIM.app
codesign --force --sign "$CODESIGN_IDENTITY" --entitlements "$XKEYIM_ENT" Release/XKeyIM.app
codesign -vvv --strict Release/XKeyIM.app

# Embed XKeyIM.app in XKey.app and sign XKey.app
mkdir -p Release/XKey.app/Contents/Resources
rm -rf Release/XKey.app/Contents/Resources/XKeyIM.app
cp -R Release/XKeyIM.app Release/XKey.app/Contents/Resources/XKeyIM.app
codesign --force --sign "$CODESIGN_IDENTITY" --entitlements "$XKEY_ENT" Release/XKey.app
codesign -vvv --strict Release/XKey.app

if [ "${INSTALL:-true}" = "true" ]; then
    echo "Installing XKey.app -> /Applications/XKey.app and XKeyIM.app -> ~/Library/Input Methods/XKeyIM.app..."
    killall XKeyIM 2>/dev/null || true
    killall XKey 2>/dev/null || true
    sleep 0.5

    mkdir -p "$HOME/Library/Input Methods"
    rm -rf "$HOME/Library/Input Methods/XKeyIM.app"
    cp -R Release/XKeyIM.app "$HOME/Library/Input Methods/XKeyIM.app"

    rm -rf "/Applications/XKey.app"
    cp -R Release/XKey.app "/Applications/XKey.app"

    # Migrate upstream preferences on first fork install if new container is empty
    OLD_PLIST="$HOME/Library/Group Containers/7E6Z9B4F2H.com.codetay.inputmethod.XKey/Library/Preferences/7E6Z9B4F2H.com.codetay.inputmethod.XKey.plist"
    NEW_DIR="$HOME/Library/Group Containers/${APP_GROUP}/Library/Preferences"
    NEW_PLIST="${NEW_DIR}/${APP_GROUP}.plist"
    if [ "$APP_GROUP" != "7E6Z9B4F2H.com.codetay.inputmethod.XKey" ] && [ -f "$OLD_PLIST" ] && [ ! -f "$NEW_PLIST" ]; then
        mkdir -p "$NEW_DIR"
        cp "$OLD_PLIST" "$NEW_PLIST"
        echo "Migrated existing settings to $NEW_PLIST"
    fi

    # Clean local Release copies so LaunchServices/Spotlight only sees /Applications/XKey.app
    rm -rf Release/XKey.app Release/XKeyIM.app

    # Refresh LaunchServices registration so open -a always launches /Applications/XKey.app
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "/Applications/XKey.app"

    # Register & enable XKeyIM input source
    swift -e '
import Carbon
import Foundation
let url = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Input Methods/XKeyIM.app") as CFURL
TISRegisterInputSource(url)
if let list = TISCreateInputSourceList(nil, true)?.takeRetainedValue() as? [TISInputSource] {
    for src in list {
        if let ptr = TISGetInputSourceProperty(src, kTISPropertyInputSourceID),
           (Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String) == "com.codetay.inputmethod.XKey" {
            TISEnableInputSource(src)
        }
    }
}
' >/dev/null 2>&1 || true

    open -a /Applications/XKey.app
    echo "Done! Select 'XKey' in macOS Keyboard Input Sources to use automatic Secure Input IMKit fallback."
fi
