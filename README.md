# ScreenSwoop · Remote desktop for Mac, iPad and iPhone

[简体中文](README.zh-CN.md) · **[Download ScreenSwoop Direct for Mac (v0.0.3)](https://github.com/nickcpan/screenswoop/releases/download/v0.0.3/ScreenSwoop-0.0.3.dmg)** · [Build the iPhone and iPad preview](mobile/README.md#build-the-preview) · [Set up your Mac](#screenswoop-host)

ScreenSwoop is a native remote desktop app for controlling a Mac from an iPhone, iPad or another Mac. The desktop can fit the screen you’re holding, and apps on the remote Mac can use the microphone and camera on the device in front of you. You can build it from source and connect over your local network, a VPN or your own relay without a subscription.

## A Mac desktop that fits your screen

On supported Macs, **Fit to Window** creates a virtual display that matches your screen. Turn your iPhone sideways while reading and the Mac desktop widens. In the recording below, the browser stays on the same page as a second window comes into view beside it.

<p align="center">
  <img src="docs/images/fit-iphone-rotation.gif" width="780" alt="An iPhone turns from portrait to landscape. The remote Mac desktop widens, revealing a second window beside the browser.">
</p>

**The same page on iPad.** In portrait, the browser takes up most of the desktop. In landscape, Finder and the browser share the screen. Open either screenshot for a closer look, or [watch the iPad rotate](docs/images/fit-ipad-rotation.gif).

<p align="center">
  <a href="docs/images/fit-ipad-portrait.webp"><img src="docs/images/fit-ipad-portrait.webp" width="28%" alt="iPad in portrait with the project README open in a tall Mac browser window"></a>
  <a href="docs/images/fit-ipad-landscape.webp"><img src="docs/images/fit-ipad-landscape.webp" width="66%" alt="iPad in landscape with Finder on the left and the same project README on the right"></a>
</p>

Fit to Window is on by default on supported Macs. In **Session Controls**, you can adjust the text size or switch to a physical Mac display. When connecting from another Mac, Fit to Window follows the size of the session window. [See the iPhone display controls](docs/images/fit-iphone-controls.webp)

## Use your microphone or camera in a remote Mac app

Take a video call in an app on your remote Mac using the microphone and camera on the iPhone, iPad or Mac in front of you. On iPhone and iPad, you can switch to the rear camera to show someone what you’re working on.

1. On the shared Mac, install **ScreenSwoop Direct** in **Applications**. In **Settings → Permissions**, enable **Client microphone** or **Client camera**. Direct includes an optional microphone driver and a camera extension. Follow the setup prompts for the input you want.
2. On the controlling device, tap the microphone or camera in the session toolbar to share it. Each connection starts with both off.
3. In the remote Mac app’s input menus, choose **ScreenSwoop Microphone** and **ScreenSwoop Camera**. You can try both in **QuickTime Player → File → New Movie Recording**. Capture starts when an app opens the input and pauses when the last app releases it.

Use matching builds on both devices. Camera forwarding supports 720p H.264 at up to 30 fps. [Microphone setup](docs/connecting.md#share-your-microphone) · [Camera setup](docs/connecting.md#share-your-camera)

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

<p align="center">
  <img src="docs/images/screenswoop-mac.png" width="620" alt="ScreenSwoop on macOS showing Quick connect and saved Macs reachable by local IP address or device ID">
</p>

On macOS, each remote Mac opens in its own window. You can [work with several Macs at once](docs/connecting.md#work-with-several-macs) and reconnect to a saved Mac at its last window size.

[More connection options and troubleshooting](docs/connecting.md) · [iPad and iPhone gestures](mobile/README.md#connect-to-a-mac)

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

Yes. Choose a physical display from the session’s display menu. Switch back to **Fit to Window** on a supported Mac when you want the desktop to follow your window size or the orientation of your iPhone or iPad.

## Source code and licensing

ScreenSwoop is source-available under the [ScreenSwoop Community License 1.0](LICENSE). You can audit the code, share source forks, build for private use and host a private relay. Public builds (even free ones), commercial products and third-party hosted services require separate permission.

[Licensing FAQ](docs/licensing.md) · [Contributing](CONTRIBUTING.md) · [Architecture](docs/distribution-architecture.md) · [Build and test](docs/build-and-release.md) · [App Store notes](docs/app-store-compliance.md) · [Relay](relay/README.md)
