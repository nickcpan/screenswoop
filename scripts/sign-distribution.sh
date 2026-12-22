# Resolve the actual signer even when IDENTITY is a fingerprint or partial name.
# Leave SIGN_FLAGS in the caller so the DMG uses the same timestamp policy.
sign_distribution_app() {
  local signature team executable="$APP/Contents/MacOS/ScreenSwoop"
  SIGN_FLAGS=()
  if [[ "$IDENTITY" == - ]]; then
    team=TESTONLY00
  else
    codesign --force --sign "$IDENTITY" --timestamp=none "$executable"
    signature="$(codesign --display --verbose=2 "$executable" 2>&1)"
    team="$(sed -n 's/^TeamIdentifier=//p' <<< "$signature")"
    if [[ ! "$team" =~ ^[A-Z0-9]{10}$ ]]; then
      echo "Cannot resolve Apple signing team for $APP" >&2
      return 1
    fi
    if [[ "$MODE" == --notarize ]] || grep -q '^Authority=Developer ID Application:' <<< "$signature"; then
      SIGN_FLAGS=(--timestamp)
    fi
  fi

  (
    entitlements="$(mktemp "$BUILD_DIR/.signing.XXXXXXXX")"
    trap 'rm "$entitlements"' EXIT
    sed "s/\$(DEVELOPMENT_TEAM)/$team/g" "$1" > "$entitlements"
    if [[ -n "${DIRECT_PROFILE:-}" || "${CAMERA_TEST_BUILD:-0}" == 1 ]]; then
      "$ROOT/scripts/build-camera.sh" "$APP" "$IDENTITY" "$team" "$entitlements" \
        ${SIGN_FLAGS[@]+"${SIGN_FLAGS[@]}"}
    elif [[ "$IDENTITY" == - ]]; then
      /usr/libexec/PlistBuddy -c 'Delete :com.apple.security.application-groups' "$entitlements"
    fi
    codesign --force --sign "$IDENTITY" --options runtime --entitlements "$entitlements" \
      ${SIGN_FLAGS[@]+"${SIGN_FLAGS[@]}"} "$APP"
  )
}
