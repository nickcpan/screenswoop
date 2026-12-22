#!/usr/bin/env bash
# Copyright 2026 ScreenSwoop Contributors
# Licensed under the ScreenSwoop Community License 1.0
# Build and sign nested code before signing the containing Direct application.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
app="${1:?Expected containing application}"
identity="${2:?Expected signing identity}"
team="${3:?Expected signing team}"
app_entitlements="${4:?Expected prepared Direct entitlements}"
shift 4
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT

direct_id="${DIRECT_BUNDLE_ID:-xyz.pan1c.remote}"
extension_id="$direct_id.camera.extension"
extensions="$app/Contents/Library/SystemExtensions"
extension="$extensions/$extension_id.systemextension"
if [[ "$identity" == - ]]; then
    [[ "${CAMERA_TEST_BUILD:-0}" == 1 && "$team" == TESTONLY00 && -z "${DIRECT_PROFILE:-}${CAMERA_EXTENSION_PROFILE:-}" ]] ||
        { echo 'Only CAMERA_TEST_BUILD without profiles supports ad-hoc camera signing.' >&2; exit 1; }
elif [[ -z "${DIRECT_PROFILE:-}" ]]; then
    echo "Camera activation requires DIRECT_PROFILE for $direct_id." >&2
    exit 1
fi

"$root/driver/camera/build.sh" "$extensions" "$team"
# The extension has its own version, independent of ordinary Direct updates.
sed -e "s/\$(DEVELOPMENT_TEAM)/$team/g" -e "s/\$(DIRECT_BUNDLE_ID)/$direct_id/g" \
    "$root/driver/camera/Camera.entitlements" > "$stage/extension.plist"
/usr/libexec/PlistBuddy -c "Add :com.apple.developer.system-extension.install bool true" \
    -c "Add :com.apple.security.application-groups: string $team.$direct_id.camera" "$app_entitlements"
for locale in "$extension/Contents/Resources/"*.lproj; do
    cat "$locale/InfoPlist.strings" >> "$app/Contents/Resources/$(basename "$locale")/InfoPlist.strings"
done
plutil -insert NSSystemExtensionUsageDescription -string \
    "Make ScreenSwoop Camera available to Mac apps during a remote session." "$app/Contents/Info.plist"

provision() {
    local bundle="$1" identifier="$2" profile="$3" target="$4"
    [[ -n "$profile" ]] || return 0
    security cms -D -i "$profile" > "$stage/profile.plist"
    python3 - "$stage/profile.plist" "$team" "$identifier" "$target" <<'PY'
import plistlib, sys, datetime
path, team, identifier, target = sys.argv[1:]
with open(path, 'rb') as fp: profile = plistlib.load(fp)
grants = profile['Entitlements']
if (team not in profile['TeamIdentifier']
        or grants.get('com.apple.application-identifier') != team + '.' + identifier
        or profile['ExpirationDate'] <= datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)):
    sys.exit("Expired or mismatched macOS provisioning profile for " + identifier)
with open(target, 'rb') as fp: entitlements = plistlib.load(fp)
key = 'com.apple.developer.system-extension.install'
if entitlements.get(key) and grants.get(key) is not True:
    sys.exit("Missing System Extension capability for " + identifier)
entitlements['com.apple.application-identifier'] = team + '.' + identifier
entitlements['com.apple.developer.team-identifier'] = team
with open(target, 'wb') as fp: plistlib.dump(entitlements, fp)
PY
    cp "$profile" "$bundle/Contents/embedded.provisionprofile"
}
provision "$app" "$direct_id" "${DIRECT_PROFILE:-}" "$app_entitlements"
provision "$extension" "$extension_id" "${CAMERA_EXTENSION_PROFILE:-}" "$stage/extension.plist"
xattr -cr "$extension"
codesign --force --sign "$identity" --options runtime "$@" --entitlements "$stage/extension.plist" "$extension"
codesign --verify --strict --all-architectures "$extension"
