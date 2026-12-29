#!/bin/bash
# Package "build/Unmount Bar.app" as a disk image for a GitHub release.
#
#   scripts/package-release.sh
#
# Writes build/release/UnmountBar-<version>.dmg and its .sha256.
#
# Notarization runs when these are set (GitHub secrets in release.yml):
#   WL_SIGN_IDENTITY            the Developer ID Application identity the app was signed with
#   ASC_KEY_PATH, ASC_KEY_ID, ASC_ISSUER_ID   an App Store Connect API key

set -euo pipefail
cd "$(dirname "$0")/.."

APP="build/Unmount Bar.app"
OUT=build/release
[ -d "$APP" ] || { echo "build the app first: scripts/build-app.sh" >&2; exit 1; }
VERSION=$(defaults read "$PWD/$APP/Contents/Info.plist" WLVersion)
NAME="UnmountBar-$VERSION.dmg"
VOLUME="Unmount Bar $VERSION"

rm -rf "$OUT"
mkdir -p "$OUT"
[ -f Resources/dmg-background.png ] || swift scripts/make-dmg-background.swift Resources/dmg-background.png
if [ -e "/Volumes/$VOLUME" ]; then
  echo "eject \"/Volumes/$VOLUME\" first" >&2
  exit 1
fi
# A Retina background: dmgbuild takes a TIFF holding both sizes.
tiffutil -cathidpicheck Resources/dmg-background.png Resources/dmg-background@2x.png -out build/dmg-background.tiff
DMGBUILD=${DMGBUILD:-dmgbuild}
"$DMGBUILD" -s scripts/dmg-settings.py -D app="$APP" -D background=build/dmg-background.tiff \
  -D icon=Resources/AppIcon.icns "$VOLUME" "$OUT/$NAME"

if [ -n "${WL_SIGN_IDENTITY:-}" ] && [ "$WL_SIGN_IDENTITY" != "-" ]; then
  codesign --force --timestamp --sign "$WL_SIGN_IDENTITY" "$OUT/$NAME"
  if [ -n "${ASC_KEY_PATH:-}" ] && [ -n "${ASC_KEY_ID:-}" ] && [ -n "${ASC_ISSUER_ID:-}" ]; then
    xcrun notarytool submit "$OUT/$NAME" --key "$ASC_KEY_PATH" --key-id "$ASC_KEY_ID" \
      --issuer "$ASC_ISSUER_ID" --wait
    xcrun stapler staple "$OUT/$NAME"
  fi
fi

# The app copied off the image must still pass a strict signature check.
CHECK=$(mktemp -d)
hdiutil attach -nobrowse -readonly -noautoopen -mountpoint "$CHECK/mnt" "$OUT/$NAME" >/dev/null
ditto "$CHECK/mnt/Unmount Bar.app" "$CHECK/Unmount Bar.app"
hdiutil detach -force "$CHECK/mnt" >/dev/null
codesign --verify --strict "$CHECK/Unmount Bar.app"
rm -rf "$CHECK"
(cd "$OUT" && shasum -a 256 "$NAME" > "$NAME.sha256")
ls -l "$OUT"
