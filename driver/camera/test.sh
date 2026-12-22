#!/bin/bash
# Copyright (c) ScreenSwoop Contributors. ScreenSwoop Community License 1.0.
set -euo pipefail

source_dir="$(cd "$(dirname "$0")" && pwd)"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
team=ABCDE12345
identifier=xyz.pan1c.remote.camera.extension
bundle="$stage/$identifier.systemextension"
plist="$bundle/Contents/Info.plist"

"$source_dir/build.sh" "$stage" "$team" 2.3.4 123
/usr/bin/plutil -lint "$plist" "$source_dir/Camera.entitlements"
architectures="$(xcrun lipo -archs "$bundle/Contents/MacOS/$identifier")"
[[ "$architectures" == "x86_64 arm64" || "$architectures" == "arm64 x86_64" ]]
plist_value() {
    /usr/libexec/PlistBuddy -c "Print :$1" "$plist"
}

[[ "$(plist_value CFBundlePackageType)" == "SYSX" ]]
[[ "$(plist_value CFBundleIdentifier)" == "$identifier" ]]
[[ "$(plist_value CFBundleExecutable)" == "$identifier" ]]
[[ "$(plist_value CFBundleShortVersionString)" == 2.3.4 ]]
[[ "$(plist_value CFBundleVersion)" == 123 ]]
[[ "$(plist_value LSMinimumSystemVersion)" == 14.0 ]]
[[ "$(plist_value CMIOExtension:CMIOExtensionMachServiceName)" == "$team.xyz.pan1c.remote.camera" ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.app-sandbox' "$source_dir/Camera.entitlements")" == true ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.application-groups:0' "$source_dir/Camera.entitlements")" == '$(DEVELOPMENT_TEAM).xyz.pan1c.remote.camera' ]]
echo "ScreenSwoop Camera build checks passed"

manager_dir="$source_dir/../CameraManager"
xcrun swiftc "$source_dir/../../app/Sources/ScreenSwoopHosting/CameraSettings.swift" "$manager_dir/Tests/CameraSettingsTests.swift" \
    -o "$stage/camera-settings-tests"
"$stage/camera-settings-tests"
