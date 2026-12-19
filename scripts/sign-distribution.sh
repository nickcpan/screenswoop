# Resolve the actual signer even when IDENTITY is a fingerprint or partial name.
# Leave SIGN_FLAGS in the caller so the DMG uses the same timestamp policy.
sign_distribution_app() {
  local signature team
  codesign --force --sign "$IDENTITY" --timestamp=none "$APP"
  signature="$(codesign --display --verbose=2 "$APP" 2>&1)"
  team="$(sed -n 's/^TeamIdentifier=//p' <<< "$signature")"
  if [[ ! "$team" =~ ^[A-Z0-9]{10}$ ]]; then
    echo "Cannot resolve Apple signing team for $APP" >&2
    return 1
  fi

  # Request a secure timestamp for distribution. Keep codesign defaults for development.
  SIGN_FLAGS=()
  if [[ "$MODE" == --notarize ]] || grep -q '^Authority=Developer ID Application:' <<< "$signature"; then
    SIGN_FLAGS=(--timestamp)
  fi

  (
    entitlements="$(mktemp "$BUILD_DIR/.signing.XXXXXXXX")"
    trap 'rm "$entitlements"' EXIT
    sed "s/\$(DEVELOPMENT_TEAM)/$team/g" "$1" > "$entitlements"
    codesign --force --sign "$IDENTITY" --options runtime --entitlements "$entitlements" \
      ${SIGN_FLAGS[@]+"${SIGN_FLAGS[@]}"} "$APP"
  )
}
