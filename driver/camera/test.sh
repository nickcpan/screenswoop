#!/bin/bash
# Copyright (c) ScreenSwoop Contributors. ScreenSwoop Community License 1.0.
set -euo pipefail

source_dir="$(cd "$(dirname "$0")" && pwd)"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
team=ABCDE12345
export DIRECT_BUNDLE_ID=com.example.custom-direct
identifier="$DIRECT_BUNDLE_ID.camera.extension"
bundle="$stage/$identifier.systemextension"
plist="$bundle/Contents/Info.plist"

"$source_dir/build.sh" "$stage" "$team"
/usr/bin/plutil -lint "$plist" "$source_dir/Camera.entitlements"
architectures="$(xcrun lipo -archs "$bundle/Contents/MacOS/$identifier")"
[[ "$architectures" == "x86_64 arm64" || "$architectures" == "arm64 x86_64" ]]
plist_value() {
    /usr/libexec/PlistBuddy -c "Print :$1" "$plist"
}

[[ "$(plist_value CFBundlePackageType)" == "SYSX" ]]
[[ "$(plist_value CFBundleIdentifier)" == "$identifier" ]]
[[ "$(plist_value CFBundleExecutable)" == "$identifier" ]]
for key in CFBundleShortVersionString CFBundleVersion; do
    [[ "$(plist_value "$key")" == "$(plutil -extract "$key" raw -o - "$source_dir/Info.plist")" ]]
done
[[ "$(plist_value LSMinimumSystemVersion)" == 14.0 ]]
[[ "$(plist_value CMIOExtension:CMIOExtensionMachServiceName)" == "$team.$DIRECT_BUNDLE_ID.camera" ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.app-sandbox' "$source_dir/Camera.entitlements")" == true ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.application-groups:0' "$source_dir/Camera.entitlements")" == '$(DEVELOPMENT_TEAM).$(DIRECT_BUNDLE_ID).camera' ]]
echo "ScreenSwoop Camera build checks passed"

xcrun swiftc "$source_dir/../../app/Sources/ScreenSwoopHosting/CameraSettings.swift" "$source_dir/CameraSettingsTests.swift" \
    -o "$stage/camera-settings-tests"
"$stage/camera-settings-tests"

xcrun swiftc -parse-as-library -swift-version 6 -warnings-as-errors \
    "$source_dir/CameraProvider.swift" "$source_dir/CameraOutput.swift" "$source_dir/TestCameraOutput.swift" \
    -o "$stage/camera-output-tests"
"$stage/camera-output-tests"
