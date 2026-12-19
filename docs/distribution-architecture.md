# ScreenSwoop Distribution Architecture

ScreenSwoop builds two macOS editions and an iOS / iPadOS client. The [ScreenSwoop Community License 1.0](../LICENSE) covers the source-available project. Swift Package Manager and XcodeGen define which modules each edition links.

The Apple apps are clean-room Swift implementations with no third-party runtime dependencies. The [SwiftDeskKit package](../Packages/SwiftDeskKit) uses Network.framework for QUIC, CryptoKit for cryptography, VideoToolbox and AudioToolbox for media codecs, and Metal for rendering. The [connection guide](connecting.md) covers local discovery, direct connections and self-hosted relays.

| Edition | Distribution | Default bundle ID | Connect to a Mac | Share this Mac |
|---|---|---|---|---|
| ScreenSwoop Direct | Developer ID-signed, notarized DMG | `xyz.pan1c.remote` | Yes | Yes |
| ScreenSwoop Store | Mac App Store, App Sandbox | `xyz.pan1c.remote.store` | Yes | |
| ScreenSwoop Mobile | iOS / iPadOS App Store | `xyz.pan1c.remote` | Yes | |

## Client and Host Modules

The Direct entry point supplies its in-process sharing service from `ScreenSwoopHosting`. Client identity, networking preferences, and Bonjour browsing work independently of that service.

- `SwiftDeskCore` defines the protocol, capability models, cryptography, QUIC and relay transports, codecs, and Metal renderer.
- `SwiftDeskClient` uses Core to connect to a remote Mac, negotiate capabilities, decode audio and video, and send supported input, clipboard, and file events.
- `SwiftDeskHostCore` implements the host session server and its runtime interfaces. It enforces negotiated capabilities when processing client messages.
- `SwiftDeskHostFull` implements the Direct host's ScreenCaptureKit capture, virtual displays, system audio, input injection, window relocation, and lock-screen handling. **Fit to Window** resizes a virtual display in place when the client window changes size or the iPad rotates. Direct also includes the [synthetic `mock` peer](build-and-release.md#try-the-preview) for local testing.

Store and Mobile link the client and its public API dependencies. The `SwiftDeskHost*` modules and local permission requests for screen capture and Accessibility are exclusive to Direct. Store's **Connect** page provides a **Learn More** link to the [host setup documentation](../README.md#screenswoop-host).

The Direct host intersects environment capabilities, permissions, user policy, and client preferences before advertising features. All clients use the negotiated capabilities to determine which controls to show, including adaptive Retina display resizing. The server enforces the same constraints when handling input, display, clipboard, and file transfer messages.

## Identity and Settings

- Direct and Store share the per-Mac device identity, favorites, and relay credentials when signed by the same team and using the App Group `<TeamID>.screenswoop`. The identity's private key is stored in `device-identity.key` in the protected group container.
- Each edition has its own Keychain service for saved connection passwords. Direct uses `xyz.pan1c.remote.connection` and Store uses `xyz.pan1c.remote.store.connection`. Direct keeps its incoming connection settings and host password separately. LAN discovery is local to each edition so browsing from Store never enables Bonjour advertising in Direct.
- Ad-hoc builds use per-app storage. Store uses its sandbox container, while Direct uses its application support directory. Store's bundle ID is configurable with `STORE_BUNDLE_ID` at build or archive time.

## App purchases and relay access

Local QUIC connections and private self-hosted relays work without ScreenSwoop accounts or subscriptions. The planned mobile app purchase and optional managed relay subscription are separate. The community build enables the mobile client and self-hosting by default. It grants no access to the official relay. The hosted service must verify subscription access on the server independently of the client build.
