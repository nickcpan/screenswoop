#!/usr/bin/env bash
# Copyright 2026 ScreenSwoop Contributors
# Licensed under the ScreenSwoop Community License 1.0
# Build the optional, system-wide input driver. Only Direct embeds this installer.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUTPUT="${1:?Usage: build-microphone.sh output.pkg signing-identity}"
IDENTITY="${2:?Missing signing identity}"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT

"$ROOT/driver/build.sh" "$stage/root"
driver="$stage/root/ScreenSwoopMicrophone.driver"
mkdir -p "$driver/Contents/Resources"
cp "$ROOT/LICENSE" "$driver/Contents/Resources/"
signing=()
if [[ "$IDENTITY" != - ]]; then
    signing+=(--options runtime)
    if [[ "${3:-}" == --notarize || "$IDENTITY" == "Developer ID Application:"* ]]; then
        signing+=(--timestamp)
    fi
fi
xattr -cr "$stage/root"
codesign --force --sign "$IDENTITY" ${signing[@]+"${signing[@]}"} "$driver"
codesign --verify --strict "$driver"

# Always target HAL, even if Spotlight finds another copy in a build directory.
pkgbuild --analyze --root "$stage/root" "$stage/components.plist"
plutil -replace 0.BundleIsRelocatable -bool NO "$stage/components.plist"
installer=()
if [[ -n "${INSTALLER_IDENTITY:-}" ]]; then
    installer+=(--sign "$INSTALLER_IDENTITY" --timestamp)
fi
pkgbuild --root "$stage/root" --component-plist "$stage/components.plist" \
    --scripts "$ROOT/scripts/microphone-installer" --install-location /Library/Audio/Plug-Ins/HAL --ownership recommended \
    --identifier xyz.pan1c.remote.microphone.pkg --version 2 \
    ${installer[@]+"${installer[@]}"} "$OUTPUT"
