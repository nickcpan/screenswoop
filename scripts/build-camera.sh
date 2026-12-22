#!/usr/bin/env bash
# Copyright 2026 ScreenSwoop Contributors
# Licensed under the ScreenSwoop Community License 1.0
# Package the on-demand background helper. Direct never needs system-extension.install.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
output="${1:?Expected output.pkg}"
identity="${2:?Expected signing identity}"
version="${3:?Expected version}"
build="${4:?Expected build number}"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
app="$stage/root/ScreenSwoop Camera.app"
contents="$app/Contents"
binary="$contents/MacOS/ScreenSwoopCamera"
manager_id=xyz.pan1c.remote.camera
extension_id="$manager_id.extension"
extensions="$contents/Library/SystemExtensions"
extension="$extensions/$extension_id.systemextension"
mkdir -p "$contents/MacOS" "$contents/Resources"
cp "$root/LICENSE" "$contents/Resources"
cp "$root/app/Sources/ScreenSwoopCommon/Resources/AppIcon.icns" "$contents/Resources"
cp -R "$root/driver/CameraManager/"*.lproj "$contents/Resources/"
cat > "$contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>CFBundleIdentifier</key><string>$manager_id</string>
    <key>CFBundleExecutable</key><string>ScreenSwoopCamera</string>
    <key>CFBundleDisplayName</key><string>ScreenSwoop Camera</string>
    <key>CFBundleName</key><string>ScreenSwoop Camera</string>
    <key>CFBundleIconFile</key><string>AppIcon.icns</string>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>LSBackgroundOnly</key><true/>
    <key>ScreenSwoopCameraIPCVersion</key><integer>1</integer>
    <key>ScreenSwoopCameraReportsReaders</key><true/>
    <key>CFBundleShortVersionString</key><string>$version</string>
    <key>CFBundleVersion</key><string>$build</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSSystemExtensionUsageDescription</key>
    <string>Make ScreenSwoop Camera available to Mac apps during a remote session.</string>
</dict></plist>
PLIST

for arch in arm64 x86_64; do
    xcrun --sdk macosx swiftc -O -parse-as-library -swift-version 6 -target "$arch-apple-macosx14.0" \
        "$root/driver/CameraManager/CameraManager.swift" \
        "$root/app/Sources/ScreenSwoopHosting/CameraHelperProtocol.swift" -o "$stage/$arch"
done
xcrun lipo -create "$stage/arm64" "$stage/x86_64" -output "$binary"

signing=(--options runtime)
if [[ "$identity" == - && "${CAMERA_TEST_BUILD:-}" == 1 ]]; then
    # CI can validate the entire installer layout without a signing identity.
    team=TESTONLY00
elif [[ "$identity" == - || -z "${CAMERA_MANAGER_PROFILE:-}" ]]; then
    echo "Camera activation requires an Apple signing identity and CAMERA_MANAGER_PROFILE." >&2
    exit 1
else
    codesign --force --sign "$identity" --timestamp=none "$binary"
    signature="$(codesign -dv --verbose=2 "$binary" 2>&1)"
    team="$(sed -n 's/^TeamIdentifier=//p' <<< "$signature")"
    if grep -q '^Authority=Developer ID Application:' <<< "$signature"; then
        signing+=(--timestamp)
    fi
fi

# CMIO can lose the camera during a live replacement. Only request a new
# extension when its own version changes, independently of the app and helper.
"$root/driver/camera/build.sh" "$extensions" "$team"
for localization in "$contents/Resources/"*.lproj; do
    destination="$extension/Contents/Resources/$(basename "$localization")"
    mkdir -p "$destination"
    cp "$localization/InfoPlist.strings" "$destination/"
done
xattr -cr "$stage/root"
sign_camera_bundle() {
    local bundle="$1" entitlements="$2" profile="$3" bundle_id="$4"
    sed "s/\$(DEVELOPMENT_TEAM)/$team/g" "$entitlements" > "$stage/entitlements"
    if [[ -n "$profile" ]]; then
        security cms -D -i "$profile" > "$stage/profile.plist"
        python3 - "$stage/profile.plist" "$team" "$bundle_id" "$stage/entitlements" <<'PY'
import plistlib, sys, datetime
path, team, identifier, target = sys.argv[1:]
with open(path, 'rb') as fp: profile = plistlib.load(fp)
grants = profile['Entitlements']
if (team not in profile['TeamIdentifier']
        or grants.get('com.apple.application-identifier') != team + '.' + identifier
        or profile['ExpirationDate'] <= datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)):
    sys.exit("Expired or mismatched macOS provisioning profile for " + identifier)
with open(target, 'rb') as fp: entitlements = plistlib.load(fp)
key = 'com.apple.developer.system-extension.install'
if entitlements.get(key) and grants.get(key) is not True:
    sys.exit("Missing System Extension capability for " + identifier)
entitlements['com.apple.application-identifier'] = team + '.' + identifier
entitlements['com.apple.developer.team-identifier'] = team
with open(target, 'wb') as fp: plistlib.dump(entitlements, fp)
PY
        cp "$profile" "$bundle/Contents/embedded.provisionprofile"
    fi
    codesign --force --sign "$identity" "${signing[@]}" --entitlements "$stage/entitlements" "$bundle"
    codesign --verify --deep --strict "$bundle"
}
sign_camera_bundle "$extension" "$root/driver/camera/Camera.entitlements" "${CAMERA_EXTENSION_PROFILE:-}" "$extension_id"
sign_camera_bundle "$app" "$root/driver/CameraManager/CameraManager.entitlements" "${CAMERA_MANAGER_PROFILE:-}" "$manager_id"

# The on-demand installer must carry its own verified camera ticket. Never
# package a failed submission or depend on a ticket for an older helper.
if [[ "${5:-}" == --notarize || "${NOTARIZE_CAMERA:-0}" == 1 ]]; then
    "$root/scripts/notarize-artifact.sh" "$app"
elif [[ "${CAMERA_TEST_BUILD:-0}" != 1 ]]; then
    echo "Local camera build only. Set NOTARIZE_CAMERA=1 for activation on another Mac." >&2
fi

pkgbuild --analyze --root "$stage/root" "$stage/components.plist"
plutil -replace 0.BundleIsRelocatable -bool NO "$stage/components.plist"
installer=()
if [[ -n "${INSTALLER_IDENTITY:-}" ]]; then
    installer+=(--sign "$INSTALLER_IDENTITY" --timestamp)
fi
pkgbuild --root "$stage/root" --component-plist "$stage/components.plist" --ownership recommended \
    --identifier "$manager_id.pkg" --version "$build" --install-location /Applications \
    ${installer[@]+"${installer[@]}"} "$output"
