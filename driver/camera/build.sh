#!/bin/bash
# Copyright (c) ScreenSwoop Contributors. ScreenSwoop Community License 1.0.
set -euo pipefail

if [[ $# -lt 2 || $# -gt 4 || -z "$1" || ! "$2" =~ ^[A-Z0-9]{10}$ ]]; then
    echo "Usage: $0 OUTPUT_DIRECTORY TEAM_IDENTIFIER [SHORT_VERSION [BUILD_VERSION]]" >&2
    exit 2
fi

source_dir="$(cd "$(dirname "$0")" && pwd)"
identifier=xyz.pan1c.remote.camera.extension
mach_service="$2.xyz.pan1c.remote.camera"
bundle="$1/$identifier.systemextension"
executable="$bundle/Contents/MacOS/$identifier"
mkdir -p "$bundle/Contents/MacOS"
cp "$source_dir/Info.plist" "$bundle/Contents/Info.plist"
/usr/libexec/PlistBuddy \
    -c "Set :CMIOExtension:CMIOExtensionMachServiceName $mach_service" \
    -c "Set :CFBundleShortVersionString ${3:-1.0}" \
    -c "Set :CFBundleVersion ${4:-1}" \
    "$bundle/Contents/Info.plist"

sdk="$(xcrun --sdk macosx --show-sdk-path)"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
for arch in arm64 x86_64; do
    xcrun --sdk macosx swiftc -swift-version 6 -warnings-as-errors -O \
        -sdk "$sdk" -target "$arch-apple-macosx14.0" \
        "$source_dir/CameraProvider.swift" "$source_dir/main.swift" -o "$stage/$arch"
done
xcrun lipo -create "$stage/arm64" "$stage/x86_64" -output "$executable"
