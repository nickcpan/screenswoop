#!/bin/bash
# Copyright (c) ScreenSwoop Contributors. ScreenSwoop Community License 1.0.
set -euo pipefail

if [[ $# -ne 1 || -z "$1" ]]; then
    echo "Usage: $0 OUTPUT_DIRECTORY" >&2
    exit 2
fi

source_dir="$(cd "$(dirname "$0")" && pwd)"
bundle="$1/ScreenSwoopMicrophone.driver"
mkdir -p "$bundle/Contents/MacOS"
cp "$source_dir/Info.plist" "$bundle/Contents/Info.plist"
xcrun --sdk macosx clang -std=c17 -Wall -Wextra -Werror -Wno-unused-parameter -O2 \
    -arch arm64 -arch x86_64 -mmacosx-version-min=14.0 -fvisibility=hidden \
    -bundle -framework CoreFoundation \
    "$source_dir/ScreenSwoopMicrophone.c" -o "$bundle/Contents/MacOS/ScreenSwoopMicrophone"
