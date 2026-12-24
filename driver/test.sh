#!/bin/bash
# Copyright (c) ScreenSwoop Contributors. ScreenSwoop Community License 1.0.
set -euo pipefail

source_dir="$(cd "$(dirname "$0")" && pwd)"
test_dir="$(mktemp -d)"
trap 'rm -rf "$test_dir"' EXIT

"$source_dir/build.sh" "$test_dir"
bundle="$test_dir/ScreenSwoopMicrophone.driver"
plutil -lint "$bundle/Contents/Info.plist"
architectures="$(xcrun lipo -archs "$bundle/Contents/MacOS/ScreenSwoopMicrophone")"
[[ " $architectures " == *" arm64 "* && " $architectures " == *" x86_64 "* ]]
xcrun --sdk macosx clang -std=c17 -Wall -Wextra -Werror -mmacosx-version-min=14.0 \
    -framework CoreFoundation "$source_dir/TestMicrophone.c" -o "$test_dir/test-microphone"
"$test_dir/test-microphone" "$bundle"
