#!/usr/bin/env bash
# Run only on a disposable GitHub-hosted macOS runner.
set -euo pipefail
[[ "${GITHUB_ACTIONS:-}" == true && "${CI_RUNNER_TYPE:-}" == github-hosted ]] || exit 1
umask 077

missing=0
for name in DEVELOPER_ID_P12_BASE64 DEVELOPER_ID_P12_PASSWORD CAMERA_MANAGER_PROFILE_BASE64 ASC_PRIVATE_KEY_BASE64 ASC_KEY_ID ASC_ISSUER_ID; do
  if [[ -z "${!name:-}" ]]; then
    echo "::error::Missing release environment setting $name"
    missing=1
  fi
done
[[ "$missing" == 0 ]] || exit 1

dir="$(mktemp -d "$RUNNER_TEMP/signing.XXXXXXXX")"
export NOTARY_KEYCHAIN="$dir/signing.keychain-db"
cleanup() {
  security delete-keychain "$NOTARY_KEYCHAIN" 2>/dev/null || true
  rm -rf "$dir"
}
trap cleanup EXIT

printf '%s' "$DEVELOPER_ID_P12_BASE64" | base64 -D > "$dir/developer.p12"
printf '%s' "$ASC_PRIVATE_KEY_BASE64" | base64 -D > "$dir/auth.p8"
export CAMERA_MANAGER_PROFILE="$dir/camera.provisionprofile"
printf '%s' "$CAMERA_MANAGER_PROFILE_BASE64" | base64 -D > "$CAMERA_MANAGER_PROFILE"
if [[ -n "${CAMERA_EXTENSION_PROFILE_BASE64:-}" ]]; then
  export CAMERA_EXTENSION_PROFILE="$dir/camera-extension.provisionprofile"
  printf '%s' "$CAMERA_EXTENSION_PROFILE_BASE64" | base64 -D > "$CAMERA_EXTENSION_PROFILE"
fi
unset DEVELOPER_ID_P12_BASE64 ASC_PRIVATE_KEY_BASE64 CAMERA_MANAGER_PROFILE_BASE64 CAMERA_EXTENSION_PROFILE_BASE64

password="$(openssl rand -hex 32)"
security create-keychain -p "$password" "$NOTARY_KEYCHAIN"
security set-keychain-settings -lut 3600 "$NOTARY_KEYCHAIN"
security unlock-keychain -p "$password" "$NOTARY_KEYCHAIN"
security import "$dir/developer.p12" -k "$NOTARY_KEYCHAIN" -P "$DEVELOPER_ID_P12_PASSWORD" -T /usr/bin/codesign -T /usr/bin/pkgbuild -T /usr/bin/productbuild
unset DEVELOPER_ID_P12_PASSWORD
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$NOTARY_KEYCHAIN" >/dev/null
unset password
security list-keychains -d user -s "$NOTARY_KEYCHAIN"

export NOTARY_PROFILE=ScreenSwoopCI
xcrun notarytool store-credentials "$NOTARY_PROFILE" --keychain "$NOTARY_KEYCHAIN" \
  --key "$dir/auth.p8" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID"
rm "$dir/developer.p12" "$dir/auth.p8"
umask 022
UNIVERSAL=1 make notarize-direct
