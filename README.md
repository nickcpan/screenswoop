# ScreenSwoop · 随屏

ScreenSwoop is a clean-room, Apple-native remote desktop app for macOS, iPhone, and iPad — built from scratch with **Swift, Metal, VideoToolbox, ScreenCaptureKit, AudioToolbox, CryptoKit, and Network.framework QUIC**, with **zero third-party runtime dependencies** and licensed under **ScreenSwoop Community License 1.0**.

## ScreenSwoop Host

The Mac App Store edition connects to other Macs. To make a Mac available for incoming connections and remote control, use **ScreenSwoop Direct** on that Mac.

1. Quit ScreenSwoop. Open the [Direct release](https://github.com/nickcpan/screenswoop/releases/latest) `.dmg` and drag `ScreenSwoop.app` to **Applications**. If the Store edition is installed there, choose **Replace** in Finder to switch to Direct.
2. Open ScreenSwoop on the Mac you want to control and go to **Share This Mac**. Follow the setup steps to allow Screen Recording and Accessibility for ScreenSwoop, then enable incoming connections.
3. On your controller, open ScreenSwoop and connect using one of the methods below.

Direct checks GitHub Releases daily. Use **ScreenSwoop → Check for Updates…** to check immediately, or **Settings → About** to turn off automatic checks. You can read the release notes, skip a version, or download it. End remote sessions before choosing **Install and Restart**. The Mac App Store, iPhone and iPad editions update through the App Store.

Developers can build or package Direct using the [build and release guide](docs/build-and-release.md#2-screenswoop-direct-developer-id--notarization).

## Multi-Channel Distribution Architecture

ScreenSwoop builds two macOS editions and an iOS / iPadOS client from one repository.

- **ScreenSwoop Direct** (`build/direct/ScreenSwoop.app`): Complete Client + Full Host (adaptive Retina virtual displays, remote keyboard/mouse injection, window relocation, lock-screen handling, audio, clipboard, file transfer), Developer ID signed & Apple notarized.
- **ScreenSwoop Store** (`build/store/ScreenSwoop.app` / `ScreenSwoopStore.xcarchive`): Mac App Store client using public Apple APIs inside **App Sandbox**, with remote control and adaptive Retina when connected to ScreenSwoop Direct.
- **ScreenSwoop Mobile** (`mobile/`): iOS 17+ / iPadOS 17+ SwiftUI + Metal viewer (depends only on `SwiftDeskCore` + `SwiftDeskClient`).

### Modular Core (`Packages/SwiftDeskKit`)

- `SwiftDeskCore` — Protocol, wire codec, Ed25519 + TLS 1.3 security, QUIC & zero-knowledge Relay transport, hardware VideoToolbox/AudioToolbox codecs, Metal renderer, and capability models (100% public APIs).
- `SwiftDeskClient` — Client session engine with true remote capability negotiation.
- `SwiftDeskHostCore` — Runtime-agnostic host session server (`SwiftDeskHost`) with authoritative server-side capability enforcement and `HostRuntime` protocols.
- `SwiftDeskHostFull` — Full macOS host (`CGVirtualDisplay`, `CGSConfigureDisplayEnabled`, `WindowRelocator`, `InputInjector`, `LockScreenController`, `CursorMonitor`). Compile-time excluded from Store and Mobile.

See the detailed guides.

- [docs/distribution-architecture.md](docs/distribution-architecture.md)
- [docs/build-and-release.md](docs/build-and-release.md)
- [docs/app-store-compliance.md](docs/app-store-compliance.md)

## Build (Zero Third-Party Runtime Dependencies)

### macOS

```sh
# Direct (default backward-compatible targets)
make build                 # alias for make build-direct -> build/direct/ScreenSwoop.app (symlinked at build/ScreenSwoop.app)
make build PROFILE=debug   # Debug Direct build
make package               # alias for make package-direct -> signed DMG in build/direct/
make notarize              # alias for make notarize-direct -> notarized DMG in build/direct/

# Mac App Store (App Sandbox + XcodeGen + xcodebuild)
make build-store           # -> build/store/ScreenSwoop.app
make archive-store         # -> build/store/ScreenSwoopStore.xcarchive
make audit-store           # automated private-API, dependency, entitlement & sandbox audit

# Run all SwiftDeskKit + macOS app tests
make test
```

For a local smoke test in **ScreenSwoop Direct**, connect to peer `mock`. Direct launches an in-process synthetic QUIC loopback host and streams hardware-encoded HEVC video and AAC-ELD audio through the Metal pipeline. This test requires no second Mac or Screen Recording permission.

### iOS & iPadOS

```sh
bash mobile/build-app.sh iphonesimulator
bash mobile/build-app.sh iphoneos
```

## Connecting to Your Mac

- **Local Network (Bonjour)**: Off by default. Enable local network discovery on both devices to find nearby Macs and connect over QUIC.
- **Direct IP / Tailscale / VPN**: Enter a Mac's IP address, hostname, or MagicDNS name (default UDP QUIC port `24800`, or `host:port`).
- **[ScreenSwoop Relay](relay/README.md)**: Configure the same server and access token on both devices, then connect using the Mac’s device ID. Use WSS for internet connections.

## Adaptive Remote Screen

When connected to ScreenSwoop Direct, all three clients support **Fit to window** or **Fit to iPad**. Direct resizes the virtual display in place so desktop windows and capture subscriptions survive orientation and window changes.

## License

Licensed under the [ScreenSwoop Community License 1.0](LICENSE).
