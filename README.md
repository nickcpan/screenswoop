# ScreenSwoop · Remote desktop for Mac, iPad and iPhone

[简体中文](README.zh-CN.md) · **[Download ScreenSwoop Direct for Mac (v0.0.3)](https://github.com/nickcpan/screenswoop/releases/download/v0.0.3/ScreenSwoop-0.0.3.dmg)** · [Set up your Mac](#screenswoop-host) · [Latest release](https://github.com/nickcpan/screenswoop/releases/latest)

**ScreenSwoop (随屏) lets you control a Mac from an iPad, iPhone or another Mac.** This native remote desktop app works over your local network, a VPN or your own relay. You can inspect the source, build the app yourself and connect without a ScreenSwoop subscription.

**Your Mac desktop fits the screen in your hands.** Read a document in portrait, then turn your iPad sideways to see more columns in a spreadsheet. **Fit to Window** resizes the remote desktop as you rotate your iPad or resize a window on another Mac.

<p align="center">
  <img src="docs/images/screenswoop-mac.png" width="620" alt="ScreenSwoop on macOS showing Quick connect and saved Macs reachable by local IP address or device ID">
</p>

## What you can do with ScreenSwoop

- **Use Mac apps on your iPad or iPhone.** Tap to click, press and hold to right-click, and scroll with two fingers. Type on the screen or use a hardware keyboard and pointer.
- **Reach your Mac mini while you're away.** Set a permanent connection password for unattended access. Save the Mac as a favorite and choose separately whether to remember its password in Keychain.
- **Move work between Macs.** Copy text on one Mac and paste it on the other, transfer files and listen to remote audio when the shared Mac allows it.
- **Help someone with their Mac.** They can share a temporary password so you can see the problem, enable keyboard and mouse control if needed, then turn off incoming connections when you're done.

## ScreenSwoop Host

Install **ScreenSwoop Direct** on the Mac you want to control. Direct can both share this Mac and connect to other Macs. The Mac App Store, iPhone and iPad editions work as controllers only.

The [latest Mac release](https://github.com/nickcpan/screenswoop/releases/latest) runs on Apple silicon and Intel Macs with macOS 14 or later. Open the DMG, drag **ScreenSwoop** to **Applications**, then launch it from there. Direct checks for updates automatically.

[Installation help](docs/connecting.md#install-screenswoop-direct) · [Build the Mac app](docs/build-and-release.md#try-the-preview) · [Try the iPhone and iPad preview](mobile/README.md#build-the-preview)

For your first connection, put both devices on the same Wi-Fi network.

1. **On the Mac you want to control**, open **Share This Mac**. Allow **Screen Recording** to share the screen. Enable **Accessibility & input** for remote control.
2. Turn on **Allow incoming connections** and keep **Direct IP Access** enabled. Note the IP address under **Local network** and the temporary password. If you’ve configured unattended access, use your permanent connection password.
3. **On your iPad, iPhone or other Mac**, enter that IP address and connection password in ScreenSwoop, then choose **Connect**.

On macOS, each remote Mac opens in its own window. You can [work with several Macs at once](docs/connecting.md#work-with-several-macs) and reconnect to a saved Mac at its last window size.

[More connection options and troubleshooting](docs/connecting.md) · [iPad and iPhone gestures](mobile/README.md#connect-to-a-mac)

## Use your microphone or camera in a remote Mac app

A Mac, iPad or iPhone used only to control another device needs no drivers. On the Mac you want to share, drag ScreenSwoop Direct from the DMG to **Applications**. Direct includes the camera extension and an optional microphone installer. Both permissions start off.

On the shared Mac, turn on [Client microphone](docs/connecting.md#share-your-microphone) or [Client camera](docs/connecting.md#share-your-camera) and follow any setup prompts. The corresponding button appears in the controller’s toolbar as soon as the device is ready, even during an existing session. Click or tap it to start sharing, then select **ScreenSwoop Microphone** or **ScreenSwoop Camera** in the remote app. Each connection starts with both off.

Use matching builds on the controller and shared Mac. Camera sharing now uses 720p H.264 at up to 30 fps. Choose your devices in **Session Controls** or flip between front and back cameras on iPhone or iPad. To remove the microphone driver or deactivate the camera extension, open the device’s **…** menu in **Settings → Permissions** on the shared Mac.

While sharing is on, the controller opens each physical device and sends its media only while a remote app reads the corresponding virtual input. Closing the last reader pauses capture. Opening a preview or an input level meter can start it again. Use the toolbar button to stop sharing for the session.

## Frequently asked questions

### Do I need a subscription?

No subscription is required for direct connections or your own relay. You can build ScreenSwoop from source for personal, family or internal business use at no charge. We plan to offer the official iPhone and iPad app as a one-time purchase, with a separate, optional in-app subscription for ScreenSwoop’s hosted relay.

### Can I control my Mac without an internet connection?

Yes. When both devices can reach each other on the same local network, connect by IP address or hostname. Turn on local network discovery on both devices to find nearby Macs automatically.

### How do I access my Mac away from home?

Use the Mac’s VPN address over a network such as Tailscale, or [self-host ScreenSwoop Relay](docs/connecting.md#connect-by-device-id). With the same relay configured on both devices, enter the Mac’s device ID and connection password. Relay sessions are end-to-end encrypted.

### Which devices can I use?

ScreenSwoop runs on **macOS 14 or later**, **iPadOS 17 or later** and **iOS 17 or later**. The computer you control must be a Mac running ScreenSwoop Direct.

### Can I see the Mac’s actual display instead?

Yes. Choose a physical display from the session’s display menu. Switch back to **Fit to Window** on a supported Mac when you want the desktop to follow your window size or iPad orientation.

## Source code and licensing

ScreenSwoop is source-available under the [ScreenSwoop Community License 1.0](LICENSE). You can audit the code, share source forks, build for private use and host a private relay. Public builds (even free ones), commercial products and third-party hosted services require separate permission.

[Licensing FAQ](docs/licensing.md) · [Contributing](CONTRIBUTING.md) · [Architecture](docs/distribution-architecture.md) · [Build and test](docs/build-and-release.md) · [App Store notes](docs/app-store-compliance.md) · [Relay](relay/README.md)
