#!/usr/bin/env bash
# Run only on a disposable GitHub-hosted macOS runner.
set -euo pipefail
[[ "${GITHUB_ACTIONS:-}" == true && "${CI_RUNNER_TYPE:-}" == github-hosted ]] || exit 1
umask 077

missing=0
required=(DEVELOPER_ID_P12_BASE64 DEVELOPER_ID_P12_PASSWORD DIRECT_PROFILE_BASE64 ASC_PRIVATE_KEY_BASE64 ASC_KEY_ID ASC_ISSUER_ID)
# The Installer identity may be in the Application export or supplied separately.
if [[ -n "${DEVELOPER_ID_INSTALLER_P12_BASE64:-}${DEVELOPER_ID_INSTALLER_P12_PASSWORD:-}" ]]; then
  required+=(DEVELOPER_ID_INSTALLER_P12_BASE64 DEVELOPER_ID_INSTALLER_P12_PASSWORD)
fi
for name in "${required[@]}"; do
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
if [[ -n "${DEVELOPER_ID_INSTALLER_P12_BASE64:-}" ]]; then
  printf '%s' "$DEVELOPER_ID_INSTALLER_P12_BASE64" | base64 -D > "$dir/installer.p12"
fi
printf '%s' "$ASC_PRIVATE_KEY_BASE64" | base64 -D > "$dir/auth.p8"
export DIRECT_PROFILE="$dir/direct.provisionprofile"
printf '%s' "$DIRECT_PROFILE_BASE64" | base64 -D > "$DIRECT_PROFILE"
if [[ -n "${CAMERA_EXTENSION_PROFILE_BASE64:-}" ]]; then
  export CAMERA_EXTENSION_PROFILE="$dir/camera-extension.provisionprofile"
  printf '%s' "$CAMERA_EXTENSION_PROFILE_BASE64" | base64 -D > "$CAMERA_EXTENSION_PROFILE"
fi
unset DEVELOPER_ID_P12_BASE64 DEVELOPER_ID_INSTALLER_P12_BASE64 ASC_PRIVATE_KEY_BASE64 DIRECT_PROFILE_BASE64 CAMERA_EXTENSION_PROFILE_BASE64

password="$(openssl rand -hex 32)"
security create-keychain -p "$password" "$NOTARY_KEYCHAIN"
security set-keychain-settings -lut 3600 "$NOTARY_KEYCHAIN"
security unlock-keychain -p "$password" "$NOTARY_KEYCHAIN"
security import "$dir/developer.p12" -k "$NOTARY_KEYCHAIN" -P "$DEVELOPER_ID_P12_PASSWORD" -T /usr/bin/codesign -T /usr/bin/pkgbuild -T /usr/bin/productbuild
if [[ -f "$dir/installer.p12" ]]; then
  security import "$dir/installer.p12" -k "$NOTARY_KEYCHAIN" -P "$DEVELOPER_ID_INSTALLER_P12_PASSWORD" -T /usr/bin/pkgbuild -T /usr/bin/productbuild
fi
unset DEVELOPER_ID_P12_PASSWORD DEVELOPER_ID_INSTALLER_P12_PASSWORD
rm "$dir"/*.p12
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$NOTARY_KEYCHAIN" >/dev/null
unset password
security list-keychains -d user -s "$NOTARY_KEYCHAIN"

# Resolve both private-key identities for Direct's team before starting the build.
team="$(security cms -D -i "$DIRECT_PROFILE" | plutil -extract TeamIdentifier.0 raw -o - -)"
[[ "$team" =~ ^[A-Z0-9]{10}$ ]] || { echo "::error::Invalid team in DIRECT_PROFILE_BASE64"; exit 1; }
signing_identity() {
  local result
  result="$(security find-identity -v -p "$1" "$NOTARY_KEYCHAIN" |
    awk -F '"' -v prefix="Developer ID $2: " -v suffix="($team)" \
      'index($2, prefix) == 1 && index($2, suffix) && !found { print $2; found=1 }')"
  if [[ -z "$result" ]]; then
    echo "::error::Missing Developer ID $2 certificate and private key for team $team" >&2
    return 1
  fi
  printf '%s' "$result"
}
CODESIGN_IDENTITY="$(signing_identity codesigning Application)"
INSTALLER_IDENTITY="$(signing_identity basic Installer)"
export CODESIGN_IDENTITY INSTALLER_IDENTITY

export NOTARY_PROFILE=ScreenSwoopCI
xcrun notarytool store-credentials "$NOTARY_PROFILE" --keychain "$NOTARY_KEYCHAIN" \
  --key "$dir/auth.p8" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID"
rm "$dir/auth.p8"
umask 022
UNIVERSAL=1 make notarize-direct
