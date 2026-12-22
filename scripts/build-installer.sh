#!/usr/bin/env bash
# Copyright 2026 ScreenSwoop Contributors
# Licensed under the ScreenSwoop Community License 1.0
# Only the optional microphone package refreshes Core Audio on the startup volume.
set -euo pipefail
resources="$(cd "$(dirname "$0")" && pwd)/installer-resources"
app="${1:?Expected ScreenSwoop.app}"
output="${2:?Expected output.pkg}"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
build="$(plutil -extract CFBundleVersion raw -o - "$app/Contents/Info.plist")"
codesign --verify --deep --strict "$app"
mkdir -p "$stage/root"
ditto "$app" "$stage/root/ScreenSwoop.app"
pkgbuild --analyze --root "$stage/root" "$stage/components.plist"
plutil -replace 0.BundleIsRelocatable -bool NO "$stage/components.plist"
pkgbuild --root "$stage/root" --component-plist "$stage/components.plist" \
    --install-location /Applications --ownership recommended \
    --identifier xyz.pan1c.remote.pkg --version "$build" "$stage/ScreenSwoop.pkg"
cp "$app/Contents/Resources/ScreenSwoopMicrophone.pkg" "$stage/"
camera_line=""
camera_choice=""
if [[ -f "$app/Contents/Resources/ScreenSwoopCamera.pkg" ]]; then
    cp "$app/Contents/Resources/ScreenSwoopCamera.pkg" "$stage/"
    camera_line='<line choice="camera"/>'
    camera_choice='
    <choice id="camera" title="ScreenSwoop Camera" start_selected="false"
            description="Optional for shared Macs. After installation, activate the camera under Settings → Permissions in ScreenSwoop.">
        <pkg-ref id="xyz.pan1c.remote.camera.pkg"/>
    </choice>
    <pkg-ref id="xyz.pan1c.remote.camera.pkg">#ScreenSwoopCamera.pkg</pkg-ref>'
fi
cat > "$stage/Distribution.xml" <<XML
<?xml version="1.0" encoding="UTF-8"?>
<installer-gui-script minSpecVersion="2">
    <title>ScreenSwoop</title>
    <options customize="always" require-scripts="false" hostArchitectures="arm64,x86_64"/>
    <domains enable_anywhere="false" enable_currentUserHome="false" enable_localSystem="true"/>
    <volume-check><allowed-os-versions><os-version min="14.0"/></allowed-os-versions></volume-check>
    <choices-outline>
        <line choice="app"/>
        <line choice="microphone"/>
        $camera_line
    </choices-outline>
    <choice id="app" title="ScreenSwoop" start_selected="true" start_enabled="false"
            description="Install just the app to control other devices. You can add optional devices later in Settings → Permissions.">
        <pkg-ref id="xyz.pan1c.remote.pkg"/>
    </choice>
    <choice id="microphone" title="ScreenSwoop Microphone" start_selected="false"
            description="Optional for shared Macs. Installing the microphone briefly interrupts audio for all users. Finish calls and recordings first.">
        <pkg-ref id="xyz.pan1c.remote.microphone.pkg"/>
    </choice>
    $camera_choice
    <pkg-ref id="xyz.pan1c.remote.pkg">#ScreenSwoop.pkg</pkg-ref>
    <pkg-ref id="xyz.pan1c.remote.microphone.pkg">#ScreenSwoopMicrophone.pkg</pkg-ref>
</installer-gui-script>
XML

signing=()
if [[ -n "${INSTALLER_IDENTITY:-}" ]]; then
    signing+=(--sign "$INSTALLER_IDENTITY" --timestamp)
fi
productbuild --resources "$resources" --distribution "$stage/Distribution.xml" --package-path "$stage" \
    ${signing[@]+"${signing[@]}"} "$output"
