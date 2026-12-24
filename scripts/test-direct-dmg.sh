#!/usr/bin/env bash
# Copyright 2026 ScreenSwoop Contributors
# Licensed under the ScreenSwoop Community License 1.0
# Verify a signed and notarized DMG without launching or installing the app.
set -euo pipefail
dmg="${1:?Expected notarized Direct DMG}"
scripts="$(cd "$(dirname "$0")" && pwd)"

codesign --verify --strict "$dmg"
xcrun stapler validate "$dmg"
mount="$(mktemp -d)"
attached=0
cleanup() {
    if [[ "$attached" == 1 ]]; then
        hdiutil detach "$mount" -quiet || return
    fi
    rmdir "$mount"
}
trap cleanup EXIT
hdiutil attach "$dmg" -mountpoint "$mount" -readonly -nobrowse -quiet
attached=1
app="$mount/ScreenSwoop.app"
[[ -d "$app" && "$(readlink "$mount/Applications")" == /Applications ]]
if [[ -n "$(find "$mount" -mindepth 1 -maxdepth 1 \( -name '*.pkg' -o -name '*.app' ! -name ScreenSwoop.app \) -print)" ]]; then
    echo "Unexpected app or installer at the root of the Direct DMG." >&2
    exit 1
fi

bash "$scripts/test-direct-app.sh" "$app"
xcrun stapler validate "$app"
spctl --assess --type execute -vv "$app"
pkgutil --check-signature "$app/Contents/Resources/ScreenSwoopMicrophone.pkg"

extension_id="$(plutil -extract CFBundleIdentifier raw -o - "$app/Contents/Info.plist").camera.extension"
extension="$app/Contents/Library/SystemExtensions/$extension_id.systemextension"
codesign --verify --strict --all-architectures --check-notarization "$extension"
for binary in "$app/Contents/MacOS/ScreenSwoop" "$extension/Contents/MacOS/$extension_id"; do
    lipo "$binary" -verify_arch arm64
    lipo "$binary" -verify_arch x86_64
done
echo "Verified the notarized Direct DMG, app and embedded camera extension."
