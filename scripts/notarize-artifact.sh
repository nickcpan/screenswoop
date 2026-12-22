#!/usr/bin/env bash
# Copyright 2026 ScreenSwoop Contributors
# Licensed under the ScreenSwoop Community License 1.0
# Notarize the Direct app or a distribution container.
set -euo pipefail
target="${1:?Expected a DMG, PKG or ScreenSwoop.app}"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT

case "$target" in
  */ScreenSwoop.app|ScreenSwoop.app)
    codesign --verify --deep --strict --all-architectures \
      -R="anchor apple generic and identifier \"${DIRECT_BUNDLE_ID:-xyz.pan1c.remote}\" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists" "$target"
    upload="$stage/ScreenSwoop.zip"
    ditto -c -k --keepParent "$target" "$upload"
    ;;
  *.dmg|*.pkg) upload="$target" ;;
  *) echo "Unexpected notarization target: $target" >&2; exit 1 ;;
esac

auth=(--keychain-profile "${NOTARY_PROFILE:-SwiftDesk}")
if [[ -n "${NOTARY_KEYCHAIN:-}" ]]; then
  auth+=(--keychain "$NOTARY_KEYCHAIN")
fi

result="$stage/notary-result.json"
echo "==> submitting $(basename "$upload") to Apple for notarization"
status=""
if xcrun notarytool submit "$upload" "${auth[@]}" --wait --output-format json > "$result"; then
  status="$(plutil -extract status raw -o - "$result" 2>/dev/null)" || status=""
fi
cat "$result"
if [[ "$status" != Accepted ]]; then
  echo "Apple notarization did not complete successfully." >&2
  submission="$(plutil -extract id raw -o - "$result" 2>/dev/null)" || submission=""
  if [[ -n "$submission" ]]; then
    xcrun notarytool log "$submission" "${auth[@]}" >&2 || true
  fi
  exit 1
fi
xcrun stapler staple "$target"
xcrun stapler validate "$target"
if [[ "$target" == *.app ]]; then
  codesign --verify --deep --strict --all-architectures "$target"
  spctl --assess --type execute -vv "$target"
fi
