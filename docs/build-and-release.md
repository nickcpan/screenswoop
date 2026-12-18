# Building, Packaging, Archiving, and Releasing ScreenSwoop

All macOS build outputs use isolated subdirectories under `build/` so artifacts never overwrite each other:
- `build/direct/` — ScreenSwoop Direct `.app` and signed/notarized DMGs (`build/ScreenSwoop.app` symlink preserved for backward compatibility)
- `build/store/` — Generated `ScreenSwoopStore.xcodeproj`, `ScreenSwoop.app`, and `ScreenSwoopStore.xcarchive`
- `build/mobile/` — iOS / iPadOS `ScreenSwoopMobile` DerivedData

No signing identities, Team IDs, Provisioning Profiles, passwords, or notarization credentials are hardcoded anywhere in the repository.

## 1. Quick Commands

```sh
# Run all SwiftDeskKit + macOS app unit & integration tests
make test

# Build individual macOS products (Release by default; pass PROFILE=debug for Debug)
make build-direct          # alias: make build
make build-store

# Formal Mac App Store archive (xcodebuild archive)
make archive-store

# Run automated Mac App Store compliance audit on build/store/ScreenSwoop.app
make audit-store

# Package a signed DMG (requires a signing certificate in Keychain)
make package-direct        # alias: make package

# Sign with Hardened Runtime, notarize with Apple, staple, and verify
make notarize-direct       # alias: make notarize

# Build iOS / iPadOS Release
bash mobile/build-app.sh iphonesimulator
bash mobile/build-app.sh iphoneos
```

## 2. ScreenSwoop Direct (Developer ID + Notarization)

1. Install a **Developer ID Application** certificate in Keychain.
2. Store notarization credentials once:
   ```sh
   xcrun notarytool store-credentials SwiftDesk
   ```
3. Build, package, and notarize:
   ```sh
   make notarize-direct
   # Optional overrides:
   CODESIGN_IDENTITY="Developer ID Application: ..." NOTARY_PROFILE=SwiftDesk VERSION=0.2.0 make notarize-direct
   ```
The notarized DMG is written to `build/direct/ScreenSwoop-Direct-<version>-<arch>-notarized-<build>.dmg`.

The DMG contains `ScreenSwoop.app` and a shortcut to `/Applications`. Installing a newer Direct build is a manual replacement of the existing app in Applications. See the [host setup instructions](../README.md#screenswoop-host).

### GitHub Releases

Branch pushes and pull requests run [CI](../.github/workflows/ci.yml) without signing credentials. [Release Direct](../.github/workflows/release.yml) runs the same checks before using the `release` environment on a fresh GitHub-hosted Mac.

| Environment setting | Type | Value |
| --- | --- | --- |
| `DEVELOPER_ID_P12_BASE64` | Secret | Base64 of the Developer ID Application certificate and private key exported together as a .p12 |
| `DEVELOPER_ID_P12_PASSWORD` | Secret | Password used for that export |
| `ASC_PRIVATE_KEY_BASE64` | Secret | Base64 of the App Store Connect team API key (.p8) |
| `ASC_KEY_ID` | Variable | Key ID for that team key |
| `ASC_ISSUER_ID` | Variable | Issuer ID for that team key |

Restrict the environment to trusted refs and protect release tags. Anyone who can change code on an allowed ref can affect signing. Configure reviewers if others can push to those refs.

- **Rehearse** by running Release Direct manually on `main` or pushing a trusted commit to `codex/release-preview`. Both paths use real Apple notarization and upload the DMG and checksum to an unpublished draft. Discard the test draft after inspection.
- **Publish** by pushing a new numeric version tag such as `v1.2.3` on a reviewed commit. This creates a public GitHub Release with generated notes, `ScreenSwoop-1.2.3.dmg`, and `ScreenSwoop-1.2.3.dmg.sha256`. Download both files and run `shasum -a 256 -c ScreenSwoop-1.2.3.dmg.sha256` to verify the download.

Release builds check both arm64 and x86_64 slices before signing. Use `UNIVERSAL=1 make notarize-direct` to build the same architectures locally.

## 3. ScreenSwoop Store (Mac App Store — App Sandbox + Xcode Archive)

Generated cleanly from `app/project.yml` via XcodeGen (requiring zero committed `.xcodeproj` noise).

### Local Verification Build (No Distribution Certificate Required)

```sh
make build-store
make archive-store
make audit-store
```

When `DEVELOPMENT_TEAM` is not set, `scripts/build-store.sh` performs a local ad-hoc App Sandbox signed build/archive so CI and contributors can build, launch inside a real macOS App Sandbox container, and run `make audit-store`.

Direct and Store builds signed by the same team share the device identity, favorites, and relay credentials via the macOS App Group `<TeamID>.screenswoop`. Direct derives the team from the signing identity, and Store uses `DEVELOPMENT_TEAM`. Passwords stay separate. Ad-hoc builds use per-app storage. [Apple's App Group documentation](https://developer.apple.com/documentation/xcode/accessing-app-group-containers)

### Formal Mac App Store Archive (With Provisioning Profile & Distribution Certificate)

Supply your signing parameters via environment variables:

```sh
DEVELOPMENT_TEAM="YOURTEAMID" \
STORE_BUNDLE_ID="xyz.pan1c.remote.store" \
CODE_SIGN_STYLE="Manual" \
CODE_SIGN_IDENTITY="Apple Distribution" \
PROVISIONING_PROFILE_SPECIFIER="ScreenSwoop Mac App Store" \
VERSION="0.1.0" \
BUILD_NUMBER="10" \
make archive-store
```

Then validate `build/store/ScreenSwoopStore.xcarchive` in Xcode Organizer or via `xcrun altool` / `xcodebuild -exportArchive` before submitting. Always run `make audit-store` against the archived `.app` prior to upload.
