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

**On-demand inputs** require an explicit controller action for each device. The controller requests system permission before reserving the host input. While that grant is active, the host checks for readers in its 250 ms session loop. It queries Core Audio’s system-wide running state for the input-only microphone and the camera extension’s read-only `ssr3` property for source readers. Neither check counts ScreenSwoop’s own writer. A failed check revokes the grant.

When the first reader appears, the host issues a fresh media generation. The client starts capture and the host starts its first-frame timeout. The last reader leaving cancels capture, encoding, decoding and the timeout. The grant stays in standby until reuse, revocation or cancellation. Queued packets from an earlier generation cannot populate a resumed stream. Screen lock and disconnect end the grant.

**Microphone redirection** uses the authenticated tunnel’s client-to-host audio direction. The host advertises support only with the Direct runtime, a writable virtual device and explicit local permission. The client converts local input to 48 kHz and encodes AAC-ELD. The host validates the format and decodes to 512-frame mono Float32 blocks. Screen capture and remote playback are independent.

The optional C plug-in in `driver/` implements Apple’s AudioServerPlugIn interface. It exposes one input and accepts blocks through a Core Audio custom property. A local writer lease prevents concurrent writers and stale resets. It does not authenticate local applications. The property returns no voice data on read. The plug-in discards samples when no input client is running and returns silence on underflow, expiry or mute.

**Camera redirection** uses its own authenticated client-to-host media channel over direct QUIC or the encrypted relay. Each grant is scoped to the active session and generation. The controller encodes 1280 × 720 H.264 at up to 30 fps with VideoToolbox, targeting 2 Mbps. Capture keeps only the latest raw frame under backpressure. A keyframe starts each reader interval, follows a camera switch and refreshes the stream at least once per second while frames arrive. The host rejects packets over 256 KiB or with inconsistent dimensions and waits for a keyframe after a gap. It buffers up to 31 compressed packets to preserve prediction references during bursts and coalesces decoded pictures while catching up.

The camera extension accepts 720p BGRA and publishes 720p30 in 420v, 2vuy or BGRA. Wire protocol version 2 works with extension build 116 or later. Build 117 still rejects incoming samples older than a third of a second, but can repeat the last accepted picture for up to 1.25 seconds from its timestamp during a stall. The extension clears the picture immediately when the writer stops or the last reader closes. A reader that stays open sees black after writer shutdown or frame expiry.

Direct embeds the [camera system extension](https://developer.apple.com/documentation/coremediaio/creating-a-camera-extension-with-core-media-i-o) and a signed microphone installer. Only Direct has the System Extension installation entitlement. When the user turns on a device switch, Direct waits for setup to finish and verifies that the virtual device is available before granting permission. The pending request belongs to this launch and can be cancelled from either setup view. Every session requires separate controller consent.

Direct updates microphone and camera policy on the running host, including sessions negotiating their initial capabilities. A policy revision invalidates outstanding device checks. Disabling an input closes its sink, discards queued media and sends an ordered availability update to each viewer. Re-enabling makes a fresh sharing request possible. Other host permissions still use the full service restart path.

Direct uses the SystemExtensions framework to query, activate, replace and deactivate the embedded camera. The extension checks the signing team and Direct identifier of the writer. Passive checks never activate a device. Cancelling setup revokes the intent to grant access even if macOS subsequently approves the request. When removing the microphone, Direct first revokes its permission, then asks macOS to authorize a fixed operation that checks the driver’s path and identity, removes the driver and refreshes Core Audio.

The Direct host intersects environment capabilities, permissions, user policy, and client preferences before advertising features. All clients use the negotiated capabilities to determine which controls to show, including adaptive Retina display resizing. The server enforces the same constraints when handling input, display, clipboard, and file transfer messages.

## Identity and Settings

- Direct and Store share the per-Mac device identity, favorites, and relay credentials when signed by the same team and using the App Group `<TeamID>.screenswoop`. The identity's private key is stored in `device-identity.key` in the protected group container.
- Each edition has its own Keychain service for saved connection passwords. Direct uses `xyz.pan1c.remote.connection` and Store uses `xyz.pan1c.remote.store.connection`. Direct keeps its incoming connection settings and host password separately. LAN discovery is local to each edition so browsing from Store never enables Bonjour advertising in Direct.
- Ad-hoc builds use per-app storage. Store uses its sandbox container, while Direct uses its application support directory. Store's bundle ID is configurable with `STORE_BUNDLE_ID` at build or archive time.

## App purchases and relay access

Local QUIC connections and private self-hosted relays work without ScreenSwoop accounts or subscriptions. The planned mobile app purchase and optional managed relay subscription are separate. The community build enables the mobile client and self-hosting by default. It grants no access to the official relay. The hosted service must verify subscription access on the server independently of the client build.
