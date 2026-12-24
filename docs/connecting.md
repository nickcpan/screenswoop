# Connecting to a Mac with ScreenSwoop

## Install ScreenSwoop Direct

On the Mac you want to reach, download the DMG from the [latest Direct release](https://github.com/nickcpan/screenswoop/releases/latest) or [build from source](build-and-release.md#try-the-preview). To install the DMG, quit ScreenSwoop, open the disk image and drag `ScreenSwoop.app` to **Applications**. If you’re switching from the Store edition, choose **Replace** when Finder prompts. Open ScreenSwoop from **Applications** so Direct can install future updates.

Direct includes the camera extension and an optional microphone installer. Open **Share This Mac → Optional microphone and camera** or **Settings → Permissions** on the shared Mac. The **Client microphone** and **Client camera** switches apply to current and future sessions without disconnecting viewers. Turning either off stops sharing that device immediately. Turning it back on still requires the viewer to start sharing again.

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

## Work with several Macs

On macOS, choose **Connect** for each Mac you want to control. Each opens in its own window. You can resize it or enter full screen without changing the main window. ScreenSwoop remembers the last windowed size and position for each saved Mac. A new Mac starts at the last session’s window size.

A green dot marks connected Macs. Choose **Show Remote Session** to return to an open window. You can also switch sessions from the ScreenSwoop menu bar icon. Closing the main window leaves your sessions running. To end one session, choose **Disconnect** in its toolbar.

Keyboard shortcuts and automatic clipboard syncing follow the focused session. You can drag files directly onto another session when file sync is enabled. Audio, microphone and camera controls apply to the Mac in that window. The display and quality settings in **Settings → General** apply until you adjust them in that window’s **Session Controls**.

## Share your microphone

Update the controller and shared Mac together. The new camera format uses protocol version 2 for the entire connection. The shared Mac needs Direct. A Mac running Direct or Store, an iPhone, or an iPad can send audio.

1. On the shared Mac, open **ScreenSwoop → Settings → Permissions** or **Share This Mac → Optional microphone and camera**. Turn on **Client microphone**.
2. If prompted, finish calls and recordings first. Choose **Open Installer…**, complete the installation as an administrator and close Installer. Installing the [Core Audio driver](https://developer.apple.com/documentation/coreaudio/creating-an-audio-server-driver-plug-in) briefly interrupts sound for all users. ScreenSwoop enables the permission when the microphone is ready. **Cancel** in ScreenSwoop cancels the pending permission request, even if you later finish installation.
3. In a session with the shared Mac unlocked, click or tap the slashed microphone button in the toolbar, or turn on **Session Controls → Share Microphone**. Allow microphone access on the controller if prompted. **Remote Audio** controls playback independently.
4. On the shared Mac, choose **ScreenSwoop Microphone** in the receiving app and allow the app to use a microphone. For apps that follow the system input, including Voice Memos, select it in **System Settings → Sound → Input** before recording. Use **Open Sound Settings** under **Client microphone** to get there. Check the selection again if a Bluetooth headset connects or switches devices. ScreenSwoop leaves the existing default untouched. To check the signal, use QuickTime Player’s **New Audio Recording** window, select the virtual microphone and watch the level while speaking.

In **Session Controls → Microphone Input** on a Mac, select a device or leave **Default** selected to follow changes to the system input. A specific selection stays pinned. On iPhone and iPad, the input menu appears during capture when iOS reports available inputs. Switching devices does not require a new connection.

After a Direct update, ScreenSwoop may offer to update an older installed microphone driver if **Client microphone** was already on. End calls and recordings before choosing **Open Installer…**. If you choose **Not Now**, you can later open **Settings → Permissions** and choose **… → Update Microphone…** beside **Client microphone**.

If the device is still missing, open the **…** menu beside **Client microphone** and choose **Set Up…** or **Reload Microphone…** when available. This runs the optional installer again and briefly interrupts audio. Reopen any app that still lists the old inputs. If the driver still fails to load, try restarting the shared Mac.

An orange outline means the microphone is waiting. A filled red icon means it is capturing. The controller opens the physical microphone and sends audio only while an app reads **ScreenSwoop Microphone**. A level meter or a muted call may still keep the input open. When the last reader closes it, the controller stops capturing and waits. Click or tap the toolbar icon to turn sharing off completely. Sharing starts off on every connection. Only one session can reserve the microphone at a time. It stops on disconnect, host screen lock, an input interruption or a switch to the background on iPhone or iPad. Unlock or reconnect as needed and turn sharing back on manually.

Other apps with access to this system input can also receive the sound. Share only with a trusted Mac. Use headphones when playing remote sound to reduce echo. If you selected the virtual input as the system default, switch back to your usual input when done. To uninstall, open **Settings → Permissions → Client microphone → … → Remove Microphone…** in Direct. Finish calls and recordings first. Confirm removal and approve the macOS administrator prompt. This turns off sharing, removes the driver for all users and briefly interrupts audio. If you cancel the administrator prompt, sharing stays off.

## Share your camera

Use a matching controller and Direct host with the [signed camera extension](build-and-release.md#2-screenswoop-direct-developer-id--notarization). The controlling Mac, iPhone or iPad needs a client build with **Share Camera**.

1. On the shared Mac, open **ScreenSwoop → Settings → Permissions** or **Share This Mac → Optional microphone and camera**. Turn on **Client camera**. ScreenSwoop requests activation of its embedded extension or an extension update as needed. Launch Direct from **Applications**. This version needs camera extension build 116 or later.
2. If macOS requests approval, allow **ScreenSwoop Camera** in **Camera Extensions** on macOS 15 or later, or **Privacy & Security** on macOS 14. Return to ScreenSwoop. The permission turns on when the camera is ready. You can cancel pending setup in ScreenSwoop.
3. With the shared Mac unlocked, click or tap the slashed camera button in the session toolbar, or turn on **Session Controls → Share Camera**. Allow camera access on the controller. Video is sent at up to 1280 × 720 and 30 fps using H.264. Microphone sharing is independent.
4. Select **ScreenSwoop Camera** in the remote app. To check video without recording, open QuickTime Player’s **New Movie Recording** window and choose this camera. Other apps with camera access on that Mac may also receive the picture. Only share with a trusted Mac.

When **Client camera** was already on and the extension is enabled, Direct requests a camera extension update automatically if it ships a newer build. Approve the replacement or restart the Mac if macOS asks. To retry, choose **… → Update Camera Extension** beside **Client camera** in **Settings → Permissions**.

If **Share Camera** stays disabled after approval, check the **…** menu beside **Client camera** in **Settings → Permissions**. Choose **Set Up…** if offered. If the device is missing after an update, choose **Manage in System Settings…** and turn ScreenSwoop Camera off, wait five seconds, then turn it back on. If the link opens only the parent page, go to **System Settings → General → Login Items & Extensions → Camera Extensions**. If the host still cannot see the camera, choose **Quit & Reopen…** in ScreenSwoop on the shared Mac. This disconnects viewers. Reconnect when the host is ready.

On a Mac, choose **Session Controls → Camera Input** to select a camera that supports 720p at 30 fps. On an iPhone or iPad with both cameras available, use **Flip Camera** in Session Controls or tap the rotate-camera button while sharing. Portrait video keeps its proportions with black bars at the sides. If the receiving app was open during an extension update, reopen it and select **ScreenSwoop Camera** again.

The camera waits with an orange outline until an app opens **ScreenSwoop Camera**. A preview counts, even before recording starts. During capture the icon turns solid red. Closing the last reader stops physical capture and video transmission. Opening the virtual camera again resumes both while sharing remains enabled.

Use the camera button in the toolbar to turn sharing off, including while waiting. Sharing also ends on disconnect, host lock or backgrounding the iPhone or iPad app. After stopping, confirm the virtual camera shows black. Each session starts with sharing off. To remove the device, open **ScreenSwoop → Settings → Permissions**, choose **Deactivate Camera Extension…** from the **…** menu beside **Client camera** and confirm.

## Troubleshooting

| Symptom | What to check |
| --- | --- |
| **Share This Mac** is missing | Install Direct on the Mac you want to share. The Mac App Store edition only initiates connections. |
| The Mac appears offline | Check that the Mac is awake, Direct is running, and incoming connections and Direct IP Access are enabled. For a direct connection, check that the network permits UDP traffic to the configured port. |
| You see the desktop but cannot click or type | Complete **Accessibility & input** under **Share This Mac**, then reconnect. |
| A device ID asks for relay setup | Check the relay settings on both devices. On the same local network you can also use the Mac’s IP address. |
| A saved password no longer works | Type the current connection password and choose **Update saved password** to replace the Keychain entry after connecting. You can also forget the password while keeping the Mac saved. |
