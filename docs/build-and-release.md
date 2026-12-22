# Building, Packaging, Archiving, and Releasing ScreenSwoop

## Try the preview

The [ScreenSwoop Community License 1.0](../LICENSE) allows private builds and source forks. Public binary distribution, including free downloads, requires separate permission. The publishing instructions below are for authorized distributors. See the [licensing FAQ](licensing.md) for examples.

On a Mac running macOS 14 or later, install Xcode with the Swift 6 toolchain. From the repository root, build and open ScreenSwoop Direct.

```sh
make build
open build/direct/ScreenSwoop.app
```

For a Debug build, run `make build PROFILE=debug`. Local builds can use ad-hoc signing. macOS may ask for permissions again after a rebuild.

**Try a session with one Mac.** In Direct, open **Connect**, enter `mock` as the address, leave the password blank and choose **Connect**. Direct starts a synthetic host on the loopback interface. This tests the QUIC session, HEVC video, optional AAC-ELD audio and Metal rendering without a second Mac or Screen Recording permission.

To control a real Mac, follow the [sharing setup](../README.md#screenswoop-host). For a phone or tablet, see [building the iPhone and iPad preview](../mobile/README.md#build-the-preview).

## Build outputs

Include `LICENSE` in distributed builds. The Direct and Store apps bundle it in `Contents/Resources`, the mobile app includes it as a resource, and the relay image stores it under `/usr/share/licenses/swiftdesk-relay/`. For a standalone relay executable, place `LICENSE` alongside it.

All macOS build outputs use isolated subdirectories under `build/` so artifacts never overwrite each other:
- `build/direct/` — ScreenSwoop Direct `.app` and DMGs and optional-component installers (`build/ScreenSwoop.app` symlink preserved for backward compatibility)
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

# Build a macOS installer. Only the main app is preselected.
make installer-direct

# Sign with Hardened Runtime, notarize with Apple, staple, and verify
make notarize-direct       # alias: make notarize

# Build iOS / iPadOS Release
bash mobile/build-app.sh iphonesimulator
bash mobile/build-app.sh iphoneos
```

## 2. ScreenSwoop Direct (Developer ID + Notarization)

For local development, use `CODESIGN_IDENTITY=- make build-direct` for ad-hoc signing or select an Apple Development identity to use the system's timestamp defaults. Automatic selection prefers Developer ID Application when available. Developer ID builds request a secure timestamp for the app and any DMG, so they need access to Apple's timestamp service even without notarization.

The Direct build embeds `Contents/Resources/ScreenSwoopMicrophone.pkg`. Building or launching the app never installs it. Only this optional package runs a postinstall script. On the startup volume it requests a graceful restart of Core Audio to load the driver. Finish calls and recordings before testing installation. Run `./driver/test.sh` to exercise the universal plug-in without installing it, or follow [the setup and sound check](connecting.md#share-your-microphone) on a test Mac. Local ad-hoc builds produce an unsigned installer. For distribution, [sign each nested container](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution) before notarizing the DMG.

The ScreenSwoop Camera background helper hosts the [Core Media I/O extension](https://developer.apple.com/documentation/coremediaio/creating-a-camera-extension-with-core-media-i-o). Use the same Apple team to sign Direct (`xyz.pan1c.remote`), the manager (`xyz.pan1c.remote.camera`) and its extension (`xyz.pan1c.remote.camera.extension`). Enable System Extension for the manager. Both manager and extension use the team-prefixed app group `<TEAM>.xyz.pan1c.remote.camera`. Set `CAMERA_MANAGER_PROFILE` to the path of the manager’s macOS provisioning profile authorizing system extension installation. Set `CAMERA_EXTENSION_PROFILE` if using a profile for the extension. For notarization use Developer ID profiles. Only the manager requests system extension installation privileges.

The camera extension has its own version in `driver/camera/Info.plist`. Increment its `CFBundleVersion` when shipping changes to the extension itself. Keep it stable for app and helper updates so users can keep the working camera service running. After an extension upgrade, check actual device availability even if System Settings indicates the extension is enabled.

Run `./driver/camera/test.sh` for the output format and privacy checks without installation. For a live loopback test use `CODESIGN_IDENTITY="Developer ID Application: …" ./driver/camera/check-loopback.sh` on an idle test Mac from a terminal with Camera access. This checks both directions of ScreenSwoop Camera using synthetic color patterns and verifies black video before and after the writer session. The probe limits capture to the virtual camera UID and never saves images.

Local builds omit the camera installer when no manager profile is supplied. To test packaging without installing anything, run `CAMERA_TEST_BUILD=1 CODESIGN_IDENTITY=- make installer-direct` and `./scripts/test-installer.sh build/direct/ScreenSwoop.pkg`. This ad-hoc test package cannot activate a camera. To test camera setup IPC without changing system settings, run `CODESIGN_IDENTITY="Developer ID Application: …" ./driver/CameraManager/test-ipc.sh` with the signed helper installed, or supply the helper app path as its first argument. It queries the real system extension and checks that a parent with the wrong signing identifier is refused. With the signed extension enabled and no active camera sharing session, run `CODESIGN_IDENTITY="Developer ID Application: …" ./driver/camera/check-writer.sh` using the same team that signed the extension. This opens the virtual camera’s writer twice and sends synthetic black frames without opening a physical camera. It tests queue registration, writer authentication in the real extension sandbox and sustained delivery. For an end-to-end test, [verify the live camera in QuickTime](connecting.md#share-your-camera). Confirm each optional device can be selected independently, skipped on installation and added later from Settings.

The release build notarizes and staples the camera helper before packaging it. For a local cross-Mac test with a Developer ID identity and a manager profile, set `NOTARIZE_CAMERA=1` on `make installer-direct` to submit just the helper and its embedded extension to Apple. This leaves the main app and installer outside that submission. Run `./scripts/test-installer.sh build/direct/ScreenSwoop.pkg --require-notarized-camera` to verify both the optional installer and the copy bundled for later installation. A successful signature or IPC check alone does not establish that macOS will activate the extension.

1. Install **Developer ID Application** and **Developer ID Installer** certificates and private keys in Keychain. The notarization build looks up the installer identity for the application’s team. Set `INSTALLER_IDENTITY` to choose it explicitly or to sign the package in a local build.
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
The notarized DMG and installer are written to `build/direct/` with the same base name. The updater continues to use the DMG and leaves device installation to the user.

Both editions use `/Applications/ScreenSwoop.app`. To switch from Store to Direct, quit ScreenSwoop, open the Direct DMG, drag the app to Applications and confirm **Replace** in Finder. A renamed copy or a copy in a different folder stays in place. Each edition keeps its own bundle identifier and update channel. The Direct updater refuses to overwrite a Store bundle even at the same path. See the [host setup instructions](../README.md#screenswoop-host).

### GitHub Releases

Pull requests and pushes to `main` run [CI](../.github/workflows/ci.yml) without signing credentials. [Release Direct](../.github/workflows/release.yml) runs the same checks before using the `release` environment on a fresh GitHub-hosted Mac.

| Environment setting | Type | Value |
| --- | --- | --- |
| `DEVELOPER_ID_P12_BASE64` | Secret | Base64 of one .p12 containing the Developer ID Application and Developer ID Installer identities, including both private keys |
| `DEVELOPER_ID_P12_PASSWORD` | Secret | Password used for that export |
| `CAMERA_MANAGER_PROFILE_BASE64` | Secret | Base64 of the manager’s Developer ID provisioning profile |
| `CAMERA_EXTENSION_PROFILE_BASE64` | Secret | Optional Base64 of the camera extension’s Developer ID profile |
| `ASC_PRIVATE_KEY_BASE64` | Secret | Base64 of the App Store Connect team API key (.p8) |
| `ASC_KEY_ID` | Variable | Key ID for that team key |
| `ASC_ISSUER_ID` | Variable | Issuer ID for that team key |

Protect `main` and set the `release` environment to **Protected branches only**. Require the three GitHub Actions checks (`Packages/SwiftDeskKit`, `app`, `Direct`) on pull requests. Squash merge the changes you want to ship before starting a release. Regular merges and tag pushes do not publish builds.

1. Open **Actions → Release Direct → Run workflow** and select `main`. Enter an increasing three-part version such as `0.0.3` without a leading `v` or leading zeros. The workflow rejects existing and older versions before CI and checks again before publication.
2. Choose **Draft** (default) for a rehearsal. This uses real Apple signing and notarization. Inspect the DMG, installer, both checksums and update manifest on the unpublished `preview-<run>-<attempt>` prerelease draft. It does not reserve the version or change the public feed. Discard the rehearsal after inspection.
3. To ship, run **Release Direct** with **Publish** on `main`. This builds the commit selected at dispatch, which can differ from an earlier rehearsal. After verification the workflow creates `v0.0.3` at that exact commit and publishes the latest release with generated notes and five assets. The workflow never overwrites a tag.
4. Download the DMG and checksum and run `shasum -a 256 -c ScreenSwoop-0.0.3.dmg.sha256`. Confirm that the public `ScreenSwoop-update.json` points to the new version.

If a run stops after creating a tag, compare the tag's commit with the run SHA and check whether the release is public. Do not reuse a published version or move an existing tag. If the release is incomplete, leave it unpublished, investigate the failure and dispatch a higher version from the corrected `main` commit.

To test the release policy locally without credentials or network requests, run `python3 -B scripts/test-direct-release.py`.

Release builds check both arm64 and x86_64 slices before signing. Use `UNIVERSAL=1 make notarize-direct` to build the same architectures locally.

### Direct updates

Direct checks daily by default. Choose **ScreenSwoop → Check for Updates…** for a manual check, or change automatic checks under **Settings → About**. You can read the release notes, skip a version or download it. End active remote sessions before selecting **Install and Restart**. Store and mobile editions use the App Store update channel.

The public repository serves the [latest release asset](https://docs.github.com/en/repositories/releasing-projects-on-github/linking-to-releases) at `https://github.com/nickcpan/screenswoop/releases/latest/download/ScreenSwoop-update.json`. No website, token or additional signing key is needed. The first release containing the updater must be installed manually. Until a published release has the manifest, a manual check reports that no published update was found.

Use increasing `vMAJOR.MINOR.PATCH` tags with no leading zeros. Keep the most recent stable Direct release marked **Latest** and use drafts or prereleases for testing. The client compares the three numeric components of `CFBundleShortVersionString`. A re-run with only a new build number will not prompt users. The manifest carries the version, minimum macOS version, DMG byte count and SHA-256. The client derives the DMG and release notes URLs from the validated version and fixed repository path. Forks distributing their own builds must change that path and the Direct identifier in the updater.

The release workflow compiles the manifest tool with the client's installer code. Before publishing, it checks the final signed DMG, runs Gatekeeper assessment, mounts read-only, stages a copy and verifies the app's Developer ID team, bundle identity and version. Both release and client enforce a 512 MiB DMG limit. For a rehearsal, use the existing **Release Direct** workflow on `main` and inspect the draft. A draft never changes the public feed.

Direct checks on launch when due and then daily while running. Network errors are silent during automatic checks and retried after an hour. Checks send ordinary HTTPS requests to GitHub without device credentials. The automatic-check setting, skipped version and schedule live in Direct's own preferences. Manual checks bypass the schedule and skip preference. Automatic prompts wait for the app to be active and remote sessions to end.

After the user chooses **Download Update**, Direct checks the file size and SHA-256, verifies the signed DMG and stages the app on the destination volume. **Install and Restart** rechecks the signature and session state, shuts down the core, then swaps the two bundles atomically under a cross-process lock. Direct waits for Launch Services to open a new instance before exiting. If the launch request fails, Direct swaps back and restarts the core. Ad-hoc builds, read-only volumes and installations without write access require manual installation. The updater never requests administrator privileges.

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
