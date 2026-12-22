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
    "$root/driver/camera/CheckWriter.swift" -o "$stage/CheckWriter"
codesign --force --sign "$identity" --identifier "${DIRECT_BUNDLE_ID:-xyz.pan1c.remote}" --timestamp=none \
    --options runtime "$stage/CheckWriter"
"$stage/CheckWriter"
