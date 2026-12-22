#!/usr/bin/env bash
# Copyright 2026 ScreenSwoop Contributors
# Licensed under the ScreenSwoop Community License 1.0
# Run manually on an idle Mac with the signed extension installed and enabled.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
kit="$root/Packages/SwiftDeskKit"
identity="${CODESIGN_IDENTITY:?Select a signing identity from the installed camera extension’s team.}"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT

swift build --package-path "$kit" --target SwiftDeskHostFull
lib="$(swift build --package-path "$kit" --show-bin-path)"
xcrun swiftc -target "$(uname -m)-apple-macosx14.0" -I "$lib" -I "$lib/Modules" -L "$lib" \
    -lSwiftDeskHostFull -lSwiftDeskHostCore -lSwiftDeskCore \
    "$root/driver/camera/CheckLoopback.swift" -o "$stage/CheckLoopback"
cat > "$stage/reader.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
    <key>com.apple.security.device.camera</key><true/>
</dict></plist>
PLIST
codesign --force --sign "$identity" --identifier "${DIRECT_BUNDLE_ID:-xyz.pan1c.remote}" --timestamp=none \
    --options runtime --entitlements "$stage/reader.plist" "$stage/CheckLoopback"
"$stage/CheckLoopback"
