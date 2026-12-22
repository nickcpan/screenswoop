# Connecting to a Mac with ScreenSwoop

## Install ScreenSwoop Direct

On the Mac you want to reach, download the DMG from the [latest Direct release](https://github.com/nickcpan/screenswoop/releases/latest) or [build from source](build-and-release.md#try-the-preview). To install the DMG, quit ScreenSwoop, open the disk image and drag `ScreenSwoop.app` to **Applications**. If you’re switching from the Store edition, choose **Replace** when Finder prompts. Open ScreenSwoop from **Applications** so Direct can install future updates.

If the release includes a `.pkg`, you can use macOS Installer instead. Only the app is selected by default. Leave both optional devices unchecked for a controller. Select either device on the Mac that will receive the sound or video, or add it later in **Share This Mac → Optional microphone and camera** or **Settings → Permissions**. Installing a device leaves the corresponding incoming permission off until you allow it. Changing incoming permissions disconnects existing sessions.

Follow the [ScreenSwoop Host setup](../README.md#screenswoop-host). Keep Direct running and leave **Allow incoming connections** and **Direct IP Access** on. In the current preview, turning off Direct IP Access also stops the host’s relay connection.

## Choose an address

| Where you are | What to enter in ScreenSwoop | Example |
| --- | --- | --- |
| On the same local network | The address under **Share This Mac → Local network**, or a local hostname | `192.168.1.105` or `studio.local` |
| On the same VPN | A reachable VPN address or DNS name, including a Tailscale MagicDNS name | `100.85.12.36` |
| On different networks with a shared relay | The device ID under **Share This Mac → Internet** | `A4F9-2B1C-8E3D-7F01` |

Use the ScreenSwoop **connection password** for the Mac in all three cases. Your macOS login password and the relay access token serve different purposes.

## Connect directly

If the Mac has several network connections, select the interface your other device can reach under **Share This Mac → Local network**. A Mac connected to both Wi-Fi and a VPN may show a different address for each.

Direct connections use QUIC over UDP on port `24800` by default. To use a different port, set it in **Settings → Network → Direct IP Access** on the Mac, then enter the full address on your other device. Examples include `studio.local:24801`, `192.168.1.105:24801` and `[fd00::1]:24801`.

### Find a nearby Mac automatically

Local network discovery uses Bonjour and is off by default. Enable discovery in the network settings on both devices and grant Local Network access if prompted. Select the Mac from the nearby list. If discovery is unavailable, try its IP address directly.

## Connect by device ID

The steps below use a private relay for personal, family or internal use under the [community license](../LICENSE). This setup does not require a subscription. Restrict access to your users with a relay token or private network controls.

1. [Deploy ScreenSwoop Relay](../relay/README.md#quick-deployment-docker--nginx--caddy-tls) on a server reachable by both devices. Use a secure WebSocket endpoint (`wss://`) for internet connections.
2. On the Mac running Direct, open **Settings → Network**. Enter the relay address and any required access token, then save.
3. Configure the same server and token on your other device. On iPhone or iPad, choose **Settings → Network → Self-Hosted**.
4. Wait for **Relay online** under **Share This Mac → Internet**. On your other device, enter the Mac’s device ID and connection password, then choose **Connect**.

When discovery finds the same device ID nearby, ScreenSwoop can connect locally. Choose the force-relay option to test the relay path even on the same network.

## Share your microphone

Use builds with microphone sharing on both devices. The shared Mac needs Direct. A Mac running Direct or Store, an iPhone, or an iPad can send audio.

1. On the shared Mac, go to **ScreenSwoop → Settings → Permissions** and allow **Client microphone**. Changing permissions restarts sharing, so do this before connecting.
2. Finish any calls and recordings on the shared Mac. If needed, choose **Install ScreenSwoop Microphone…** and complete the macOS installer as an administrator. The installer adds a [Core Audio driver](https://developer.apple.com/documentation/coreaudio/creating-an-audio-server-driver-plug-in) and refreshes the audio service, briefly interrupting sound for all users. Wait a few seconds for the device to appear. Only the shared Mac needs this driver.
3. Connect, unlock the shared Mac, open **Session Controls → Share Microphone** and grant microphone access on the controller when prompted. **Remote Audio** controls playback independently.
4. On the shared Mac, choose **ScreenSwoop Microphone** in the receiving app and allow the app to use a microphone. For apps that follow the system input, select it in **System Settings → Sound → Input**. ScreenSwoop leaves the existing default untouched. To check the signal, use QuickTime Player’s **New Audio Recording** window, select the virtual microphone and watch the level while speaking.

If the device is still missing, choose **Reload Microphone…** in **Settings → Permissions**. This runs the optional installer again and briefly interrupts audio. Reopen any app that still lists the old inputs. If the driver still fails to load, try restarting the shared Mac.

An orange outline means the microphone is waiting. A filled red icon means it is capturing. The controller opens the physical microphone and sends audio only while an app reads **ScreenSwoop Microphone**. A level meter or a muted call may still keep the input open. When the last reader closes it, the controller stops capturing and waits. Click or tap the toolbar icon to turn sharing off completely. Sharing starts off on every connection. Only one session can reserve the microphone at a time. It stops on disconnect, host screen lock, an input interruption or a switch to the background on iPhone or iPad. Unlock or reconnect as needed and turn sharing back on manually.

Other apps with access to this system input can also receive the sound. Share only with a trusted Mac. Use headphones when playing remote sound to reduce echo. If you selected the virtual input as the system default, switch back to your usual input when done. To uninstall, quit Direct, remove only `/Library/Audio/Plug-Ins/HAL/ScreenSwoopMicrophone.driver` using Finder with administrator approval, then restart the Mac.

## Share your camera

Use a Direct host build with the [signed camera component](build-and-release.md#2-screenswoop-direct-developer-id--notarization). The controlling Mac, iPhone or iPad needs a client build with **Share Camera**.

1. On the shared Mac, open **ScreenSwoop → Settings → Permissions** or **Share This Mac → Optional microphone and camera**. Choose **Install ScreenSwoop Camera…** if you skipped the component in Installer. If you see **Upgrade ScreenSwoop Camera…**, install the updated helper. Choose **Update Camera Extension** if offered. On-demand capture requires extension build 114 or later.
2. Choose **Activate Camera Extension**. If macOS requests approval, ScreenSwoop opens **Camera Extensions** on macOS 15 or later, or **Privacy & Security** on macOS 14. Allow **ScreenSwoop Camera** there. Use **Manage in System Settings…** to reopen the panel. Return to ScreenSwoop, allow **Client camera**, and reconnect if changing this permission disconnected you.
3. Unlock the shared Mac and turn on **Session Controls → Share Camera**. Allow camera access on the controller. Video is sent at up to 640 × 480 and 15 fps. Microphone sharing is independent.
4. Select **ScreenSwoop Camera** in the remote app. To check video without recording, open QuickTime Player’s **New Movie Recording** window and choose this camera. Other apps with camera access on that Mac may also receive the picture. Only share with a trusted Mac.

If **Share Camera** stays disabled after approval, check **Settings → Permissions** in ScreenSwoop. If the device is missing after an update, choose **Manage in System Settings…** and turn ScreenSwoop Camera off, wait five seconds, then turn it back on. If the link opens only the parent page, go to **System Settings → General → Login Items & Extensions → Camera Extensions**. If the host still cannot see the camera, choose **Quit & Reopen…** in ScreenSwoop on the shared Mac. This disconnects viewers. Reconnect when the host is ready.

The camera extension offers 30 fps output to Mac apps such as Photo Booth. The incoming video remains 640 × 480 at up to 15 fps. For a 720p output the extension preserves the image proportions and adds black bars at the sides. If the receiving app was open during an extension update, reopen it and select **ScreenSwoop Camera** again.

The camera waits with an orange outline until an app opens **ScreenSwoop Camera**. A preview counts, even before recording starts. During capture the icon turns solid red. Closing the last reader stops physical capture and video transmission. Opening the virtual camera again resumes both while sharing remains enabled.

Use the camera button in the toolbar to turn sharing off, including while waiting. Sharing also ends on disconnect, host lock or backgrounding the iPhone or iPad app. After stopping, confirm the virtual camera shows black. Each session starts with sharing off. To remove the device, choose **Deactivate Camera Extension…** in **ScreenSwoop → Settings → Permissions** and confirm. Once deactivation completes, you can move the separate ScreenSwoop Camera helper from Applications to the Trash.

## Troubleshooting

| Symptom | What to check |
| --- | --- |
| **Share This Mac** is missing | Install Direct on the Mac you want to share. The Mac App Store edition only initiates connections. |
| The Mac appears offline | Check that the Mac is awake, Direct is running, and incoming connections and Direct IP Access are enabled. For a direct connection, check that the network permits UDP traffic to the configured port. |
| You see the desktop but cannot click or type | Complete **Accessibility & input** under **Share This Mac**, then reconnect. |
| A device ID asks for relay setup | Check the relay settings on both devices. On the same local network you can also use the Mac’s IP address. |
| A saved password no longer works | Type the current connection password and choose **Update saved password** to replace the Keychain entry after connecting. You can also forget the password while keeping the Mac saved. |
