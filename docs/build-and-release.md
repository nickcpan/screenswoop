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
