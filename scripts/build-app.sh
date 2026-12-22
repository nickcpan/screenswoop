#!/usr/bin/env bash
# Builds ScreenSwoop Direct (.app) or packages it in a signed/notarized DMG.
#
#   scripts/build-app.sh [debug|release] [--dmg|--notarize]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROFILE="${1:-debug}"
MODE="${2:-}"
BUILD_DIR="$ROOT/build/direct"
LEGACY_BUILD_DIR="$ROOT/build"
APP_RESOURCES="$ROOT/app/Sources/ScreenSwoopCommon/Resources"
BUNDLE_ID="${DIRECT_BUNDLE_ID:-xyz.pan1c.remote}"
VERSION="${VERSION:-0.1.0}"
BUILD_NUMBER="${BUILD_NUMBER:-$(date +%Y%m%d.%H%M)}"

usage() {
  echo "usage: $0 [debug|release] [--dmg|--notarize]" >&2
  exit 2
}

case "$PROFILE" in
  debug)   SWIFT_FLAGS=() ;;
  release) SWIFT_FLAGS=(-c release) ;;
  *) usage ;;
esac
if [[ "${UNIVERSAL:-0}" == 1 ]]; then
  SWIFT_FLAGS+=(--arch arm64 --arch x86_64)
fi
[[ $# -le 2 ]] || usage
case "$MODE" in
  ''|--dmg|--notarize) ;;
  *) usage ;;
esac

IDENTITY="${CODESIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
  IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null)" || IDENTITIES=""
  IDENTITY="$(awk -F '"' -v mode="$MODE" '
    NF > 1 && !first { first = $2 }
    $2 ~ /^Developer ID Application:/ && !distribution { distribution = $2 }
    END { if (distribution) print distribution; else if (mode != "--notarize") print first }
  ' <<< "$IDENTITIES")"
fi
if [[ "$MODE" == --notarize && ( -z "$IDENTITY" || "$IDENTITY" == - ) ]]; then
  echo "Notarization requires a Developer ID Application signing identity (certificate and private key)." >&2
  echo "Install the identity in your keychain or select it with CODESIGN_IDENTITY." >&2
  exit 1
fi
if [[ "$MODE" == --dmg && ( -z "$IDENTITY" || "$IDENTITY" == - ) ]]; then
  echo "A signed DMG requires a signing certificate in your keychain. Select one with CODESIGN_IDENTITY." >&2
  exit 1
fi
if [[ -z "$IDENTITY" ]]; then
  echo "warning: using ad-hoc signing. macOS privacy grants may reset after a rebuild." >&2
  IDENTITY=-
fi

mkdir -p "$BUILD_DIR"
if [[ -n "$MODE" ]]; then
  STAGING_DIR="$(mktemp -d "$BUILD_DIR/.screenswoop-dmg.XXXXXX")"
  trap 'rm -rf "$STAGING_DIR"' EXIT
  # Finder offers to replace the Store client at the same path on manual installation.
  APP="$STAGING_DIR/volume/ScreenSwoop.app"
else
  APP="$BUILD_DIR/ScreenSwoop.app"
fi

echo "==> building ScreenSwoop Direct ($PROFILE)"
swift build --package-path "$ROOT/app" --product ScreenSwoop ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"}
SWIFT_BIN="$(swift build --package-path "$ROOT/app" --product ScreenSwoop ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} --show-bin-path)/ScreenSwoop"
if [[ "${UNIVERSAL:-0}" == 1 ]]; then
  lipo "$SWIFT_BIN" -verify_arch arm64
  lipo "$SWIFT_BIN" -verify_arch x86_64
fi

echo "==> assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$SWIFT_BIN" "$APP/Contents/MacOS/ScreenSwoop"
cp "$ROOT/LICENSE" "$APP/Contents/Resources/LICENSE"
if [[ "$MODE" == --notarize && -z "${INSTALLER_IDENTITY:-}" ]]; then
  codesign --force --sign "$IDENTITY" --timestamp=none "$APP/Contents/MacOS/ScreenSwoop"
  team="$(codesign -dv --verbose=2 "$APP/Contents/MacOS/ScreenSwoop" 2>&1 | sed -n 's/^TeamIdentifier=//p')"
  INSTALLER_IDENTITY="$(security find-identity -v -p basic |
    awk -F '"' -v team="($team)" '$2 ~ /^Developer ID Installer:/ && index($2, team) && !found {print $2; found=1}')"
  if [[ -z "$INSTALLER_IDENTITY" ]]; then
    echo "Set INSTALLER_IDENTITY or import a Developer ID Installer certificate for $team." >&2
    exit 1
  fi
  export INSTALLER_IDENTITY
fi
"$ROOT/scripts/build-microphone.sh" "$APP/Contents/Resources/ScreenSwoopMicrophone.pkg" "$IDENTITY" "$MODE"
if [[ -n "${CAMERA_MANAGER_PROFILE:-}" || "${CAMERA_TEST_BUILD:-0}" == 1 || "${NOTARIZE_CAMERA:-0}" == 1 || "$MODE" == --notarize ]]; then
  "$ROOT/scripts/build-camera.sh" "$APP/Contents/Resources/ScreenSwoopCamera.pkg" "$IDENTITY" "$VERSION" "$BUILD_NUMBER" "$MODE"
else
  echo "Camera manager omitted from this development build. Set CAMERA_MANAGER_PROFILE to include it."
fi
cp "$APP_RESOURCES/AppIcon.icns" "$APP_RESOURCES/BrandMark.pdf" "$APP_RESOURCES/MenuBarIcon.pdf" \
   "$APP/Contents/Resources/"
cp -R "$APP_RESOURCES/"*.lproj "$APP/Contents/Resources/"
for table in "$ROOT/app/Sources/ScreenSwoopUpdates/Resources/"*.lproj/Updates.strings; do
  locale="$(basename "$(dirname "$table")")"
  cp "$table" "$APP/Contents/Resources/$locale/"
done

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>ScreenSwoop</string>
  <key>CFBundleDisplayName</key><string>ScreenSwoop</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleExecutable</key><string>ScreenSwoop</string>
  <key>CFBundleIconFile</key><string>AppIcon.icns</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSCameraUsageDescription</key>
  <string>ScreenSwoop sends video from your camera to the remote Mac when you turn on Share Camera in a session.</string>
  <key>NSMicrophoneUsageDescription</key>
  <string>ScreenSwoop sends your microphone audio to the remote Mac when you turn on Share Microphone in a session.</string>
  <key>NSScreenCaptureUsageDescription</key>
  <string>ScreenSwoop shares this Mac's screen with a remote viewer you authorize.</string>
  <key>NSLocalNetworkUsageDescription</key>
  <string>ScreenSwoop discovers and connects to Macs on your local network over QUIC.</string>
  <key>NSBonjourServices</key>
  <array>
    <string>_swiftdesk._udp</string>
  </array>
</dict>
</plist>
PLIST

xattr -cr "$APP" 2>/dev/null || true
echo "==> signing ScreenSwoop.app (Direct)"
VERIFY_FLAGS=()
if [[ "$IDENTITY" != - ]]; then
  if [[ "$MODE" == --notarize ]]; then
    VERIFY_FLAGS=(-R '=anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists')
  fi
  source "$ROOT/scripts/sign-distribution.sh"
  sign_distribution_app "$ROOT/app/Configs/Direct.entitlements"
else
  # Keep microphone access in local ad-hoc builds without claiming a Team ID.
  (
    entitlements="$(mktemp "$BUILD_DIR/.direct-entitlements.XXXXXXXX")"
    trap 'rm "$entitlements"' EXIT
    plutil -convert xml1 -o "$entitlements" "$ROOT/app/Configs/Direct.entitlements"
    /usr/libexec/PlistBuddy -c 'Delete :com.apple.security.application-groups' "$entitlements"
    codesign --force --sign "$IDENTITY" --entitlements "$entitlements" "$APP"
  )
fi
codesign --verify --deep --strict ${VERIFY_FLAGS[@]+"${VERIFY_FLAGS[@]}"} "$APP"

if [[ -n "$MODE" ]]; then
  ARCH="$(lipo -archs "$APP/Contents/MacOS/ScreenSwoop")"
  LABEL=signed
  if [[ "$MODE" == --notarize ]]; then
    LABEL=notarized
  fi
  NAME="ScreenSwoop-Direct-$VERSION-${ARCH// /-}-$LABEL-$BUILD_NUMBER.dmg"
  IMAGE="$STAGING_DIR/$NAME"
  ln -s /Applications "$STAGING_DIR/volume/Applications"
  echo "==> creating $NAME"
  hdiutil create -fs HFS+ -format UDZO -volname "ScreenSwoop Direct" -srcfolder "$STAGING_DIR/volume" "$IMAGE"
  codesign --sign "$IDENTITY" --identifier "$BUNDLE_ID.dmg" ${SIGN_FLAGS[@]+"${SIGN_FLAGS[@]}"} "$IMAGE"
  codesign --verify --strict ${VERIFY_FLAGS[@]+"${VERIFY_FLAGS[@]}"} "$IMAGE"
  hdiutil verify "$IMAGE"
  if [[ "$MODE" == --notarize ]]; then
    INSTALLER="$STAGING_DIR/${NAME%.dmg}.pkg"
    "$ROOT/scripts/build-installer.sh" "$APP" "$INSTALLER"
    "$ROOT/scripts/notarize-artifact.sh" "$IMAGE"
    "$ROOT/scripts/notarize-artifact.sh" "$INSTALLER"
    mv -f "$INSTALLER" "$BUILD_DIR/"
  fi
  mv -f "$IMAGE" "$BUILD_DIR/$NAME"
  echo "==> done: $BUILD_DIR/$NAME"
  exit 0
fi

# Maintain backward-compatible path build/ScreenSwoop.app -> build/direct/ScreenSwoop.app
rm -rf "$LEGACY_BUILD_DIR/ScreenSwoop.app"
ln -s "direct/ScreenSwoop.app" "$LEGACY_BUILD_DIR/ScreenSwoop.app"
echo "==> done: $APP"
