#!/bin/bash
# Build "build/Unmount Bar.app": one universal bundle for Intel and Apple Silicon.
#
#   scripts/build-app.sh            release build
#   scripts/build-app.sh --debug    debug build (faster, unoptimised)
#
# Each architecture is compiled separately with --triple and the two are
# merged with lipo, so no Xcode project is involved. Xcode 26 or later must
# be selected (xcode-select): the macOS 26 SDK is what gives the alerts and
# menus Liquid Glass on macOS 26 and later.
#
# Signing: WL_SIGN_IDENTITY names a "Developer ID Application" identity.
# Without one the app is signed ad hoc, which runs on this Mac; another Mac
# then needs "Open Anyway" in System Settings › Privacy & Security once.

set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG=release
[ "${1:-}" = "--debug" ] && CONFIG=debug

APP_NAME="Unmount Bar"
EXECUTABLE="UnmountBar"
BUNDLE_ID="io.github.milka713.UnmountBar"
MIN_OS="14.0"
LAST_TAG=$(git describe --tags --abbrev=0 2>/dev/null || true)
FULL_VERSION=${WL_VERSION:-${LAST_TAG#v}}
FULL_VERSION=${FULL_VERSION:-0.1.0-dev}
SHORT_VERSION=${FULL_VERSION%%-*}
BUILD=$(git rev-list --count HEAD 2>/dev/null || echo 1)
IDENTITY=${WL_SIGN_IDENTITY:--}
# Where Check for Updates looks for new versions (GitHub "owner/repo").
UPDATE_REPOSITORY=${WL_UPDATE_REPOSITORY:-milka713/Unmount-Bar}

for arch in arm64 x86_64; do
  echo "==> building $arch ($CONFIG)"
  swift build -c "$CONFIG" --triple "$arch-apple-macosx$MIN_OS" --product "$EXECUTABLE" 2>&1 \
    | grep -vE '^\[[0-9]+/[0-9]+\]' || true
  [ -x ".build/$arch-apple-macosx/$CONFIG/$EXECUTABLE" ] || { echo "build failed ($arch)" >&2; exit 1; }
done

APP="build/$APP_NAME.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
lipo -create ".build/arm64-apple-macosx/$CONFIG/$EXECUTABLE" ".build/x86_64-apple-macosx/$CONFIG/$EXECUTABLE" \
  -output "$APP/Contents/MacOS/$EXECUTABLE"

[ -f Resources/AppIcon.icns ] || swift scripts/make-icon.swift Resources/AppIcon.icns
cp Resources/AppIcon.icns LICENSE "$APP/Contents/Resources/"
# English only for now; the Russian translation (Resources/ru.lproj) is
# kept and tested, ready to ship again.
cp -R Resources/en.lproj "$APP/Contents/Resources/"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>                 <string>$APP_NAME</string>
  <key>CFBundleDisplayName</key>          <string>$APP_NAME</string>
  <key>CFBundleIdentifier</key>           <string>$BUNDLE_ID</string>
  <key>CFBundleExecutable</key>           <string>$EXECUTABLE</string>
  <key>CFBundleIconFile</key>             <string>AppIcon</string>
  <key>CFBundlePackageType</key>          <string>APPL</string>
  <key>CFBundleShortVersionString</key>   <string>$SHORT_VERSION</string>
  <key>CFBundleVersion</key>              <string>$BUILD</string>
  <key>WLVersion</key>                    <string>$FULL_VERSION</string>
  <key>WLUpdateRepository</key>           <string>$UPDATE_REPOSITORY</string>
  <key>CFBundleDevelopmentRegion</key>    <string>en</string>
  <key>CFBundleLocalizations</key>        <array><string>en</string></array>
  <key>LSMinimumSystemVersion</key>       <string>$MIN_OS</string>
  <key>LSApplicationCategoryType</key>    <string>public.app-category.utilities</string>
  <!-- An agent: no Dock icon, no menu bar of its own. macOS lets such an
       app's menu open over another app's full-screen window. -->
  <key>LSUIElement</key>                  <true/>
  <key>NSHighResolutionCapable</key>      <true/>
  <key>NSPrincipalClass</key>             <string>NSApplication</string>
  <key>NSHumanReadableCopyright</key>     <string>© 2026 milka713. MIT License.</string>
  <!-- osascript asks for the administrator password to end root's processes. -->
  <key>NSAppleEventsUsageDescription</key> <string>$APP_NAME asks macOS for an administrator password to end system processes that keep a disk busy, and asks Finder to show a disk’s Get Info window.</string>
</dict>
</plist>
PLIST

if [ "$IDENTITY" = "-" ]; then
  codesign --force --sign - --identifier "$BUNDLE_ID" "$APP"
else
  # The hardened runtime lets the app send Apple Events (Get Info in
  # Finder) only with this entitlement.
  ENTITLEMENTS="$(mktemp -t unmountbar).plist"
  cat > "$ENTITLEMENTS" <<ENT
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>com.apple.security.automation.apple-events</key> <true/>
</dict></plist>
ENT
  codesign --force --options runtime --timestamp --entitlements "$ENTITLEMENTS" --sign "$IDENTITY" --identifier "$BUNDLE_ID" "$APP"
  rm -f "$ENTITLEMENTS"
fi
codesign --verify --strict "$APP" && echo "==> signature ok ($IDENTITY)"
echo "==> $(lipo -archs "$APP/Contents/MacOS/$EXECUTABLE")"
echo "==> $APP ($FULL_VERSION)"
