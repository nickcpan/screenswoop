# Connecting to a Mac with ScreenSwoop

## Install ScreenSwoop Direct

On the Mac you want to reach, download the DMG from the [latest Direct release](https://github.com/nickcpan/screenswoop/releases/latest) or [build from source](build-and-release.md#try-the-preview). To install the DMG, quit ScreenSwoop, open the disk image and drag `ScreenSwoop.app` to **Applications**. If you’re switching from the Store edition, choose **Replace** when Finder prompts. Open ScreenSwoop from **Applications** so Direct can install future updates.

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

## Troubleshooting

| Symptom | What to check |
| --- | --- |
| **Share This Mac** is missing | Install Direct on the Mac you want to share. The Mac App Store edition only initiates connections. |
| The Mac appears offline | Check that the Mac is awake, Direct is running, and incoming connections and Direct IP Access are enabled. For a direct connection, check that the network permits UDP traffic to the configured port. |
| You see the desktop but cannot click or type | Complete **Accessibility & input** under **Share This Mac**, then reconnect. |
| A device ID asks for relay setup | Check the relay settings on both devices. On the same local network you can also use the Mac’s IP address. |
| A saved password no longer works | Type the current connection password and choose **Update saved password** to replace the Keychain entry after connecting. You can also forget the password while keeping the Mac saved. |
