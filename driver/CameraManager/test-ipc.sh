#!/usr/bin/env bash
# Copyright 2026 ScreenSwoop Contributors
# Licensed under the ScreenSwoop Community License 1.0
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
host="$root/app/Sources/ScreenSwoopHosting"
identity="${CODESIGN_IDENTITY:?Use the same signing identity as the camera helper.}"
helper="${1:-/Applications/ScreenSwoop Camera.app}"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
xcrun swiftc -parse-as-library -swift-version 6 -target "$(uname -m)-apple-macosx14.0" \
    "$host/CameraHelperProtocol.swift" "$host/CameraHelperClient.swift" \
    "$root/driver/CameraManager/Tests/CameraHelperProbe.swift" -o "$stage/probe"
codesign --force --sign "$identity" --identifier xyz.pan1c.remote --options runtime --timestamp=none "$stage/probe"
"$stage/probe" "$helper"
cp "$stage/probe" "$stage/not-direct"
codesign --force --sign "$identity" --identifier xyz.pan1c.remote.tests --options runtime --timestamp=none "$stage/not-direct"
if "$stage/not-direct" "$helper"; then
    echo "Unexpectedly accepted the wrong parent identifier." >&2
    exit 1
fi
echo "Verified read-only camera IPC and rejection of a different signed parent."
