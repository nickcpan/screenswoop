#!/bin/bash
# Copyright (c) ScreenSwoop Contributors. ScreenSwoop Community License 1.0.
set -euo pipefail

if [[ $# -ne 2 || -z "$1" || ! "$2" =~ ^[A-Z0-9]{10}$ ]]; then
    echo "Usage: $0 OUTPUT_DIRECTORY TEAM_IDENTIFIER" >&2
    exit 2
fi

source_dir="$(cd "$(dirname "$0")" && pwd)"
direct_id="${DIRECT_BUNDLE_ID:-xyz.pan1c.remote}"
[[ "$direct_id" =~ ^[a-zA-Z0-9-]+(\.[a-zA-Z0-9-]+)+$ ]] || { echo "Invalid Direct bundle ID" >&2; exit 1; }
identifier="$direct_id.camera.extension"
mach_service="$2.$direct_id.camera"
bundle="$1/$identifier.systemextension"
executable="$bundle/Contents/MacOS/$identifier"
mkdir -p "$bundle/Contents/MacOS"
cp "$source_dir/Info.plist" "$bundle/Contents/Info.plist"
/usr/libexec/PlistBuddy \
    -c "Set :CFBundleIdentifier $identifier" \
    -c "Set :CFBundleExecutable $identifier" \
    -c "Set :CMIOExtension:CMIOExtensionMachServiceName $mach_service" \
    "$bundle/Contents/Info.plist"

cp -R "$source_dir/Resources" "$bundle/Contents/"
sdk="$(xcrun --sdk macosx --show-sdk-path)"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
for arch in arm64 x86_64; do
    xcrun --sdk macosx swiftc -swift-version 6 -warnings-as-errors -O \
        -sdk "$sdk" -target "$arch-apple-macosx14.0" \
        "$source_dir/CameraProvider.swift" "$source_dir/CameraOutput.swift" "$source_dir/main.swift" -o "$stage/$arch"
done
xcrun lipo -create "$stage/arm64" "$stage/x86_64" -output "$executable"
