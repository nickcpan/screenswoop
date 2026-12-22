# Validate shared inputs on a Mac mini

Use a test Mac, a second Mac and an iPhone or iPad. Finish any calls and recordings first. Microphone installation and removal interrupt system audio. A preview, a browser tab or an input meter on the mini can start capture during standby.

## Prepare the signed builds

- Follow [Direct signing and notarization](build-and-release.md#2-screenswoop-direct-developer-id--notarization). The Direct App ID needs **System Extension** and its own Developer ID profile in `DIRECT_PROFILE`. Use matching clients from the same revision. Protocol version 2 requires both endpoints to be updated, and the 720p writer requires extension build 116 or later.
- On the build Mac run `./scripts/test-direct-dmg.sh /path/to/ScreenSwoop.dmg` on the universal, notarized image. Keep a second signed build with a higher app version for the update test. To exercise both upgrades, increment `CFBundleVersion` in `driver/camera/Info.plist` and `driver/Info.plist` for the second build. Also prepare an app-only update with both component versions unchanged.
- Start with a clean installation. If an earlier development build left **ScreenSwoop Camera.app** on the mini, deactivate that extension using the earlier build before removing the old helper. Drag **ScreenSwoop.app** into **Applications** from the DMG. Open it there. Check that no second application is installed and both input permissions start off.

## Exercise both devices in one session

1. Connect to the mini. Turn on **Client camera** under **Settings → Permissions**. Approve the camera extension in System Settings. Check that the camera button appears on the viewer without reconnecting. Run `systemextensionsctl list` and note the active extension build.
2. Turn on **Client microphone**. Cancel once, then retry and finish Installer. The permission should remain off after cancellation and turn on once the installed device is ready.
3. Enable both on the viewer. With no readers open, expect orange standby. Open QuickTime Player’s **New Movie Recording** and select both ScreenSwoop inputs. Check the preview, level meter and red indicators. Close the window and check that the physical devices stop. Check a second reader such as Photo Booth too.
4. With both inputs active, revoke just one on the mini. Verify the other continues, the session stays connected and the revoked input goes silent or black. Re-enable it and check that the controller must explicitly start sharing again.
5. Try a second viewer, lock and unlock the mini, reconnect, and background the mobile app. A second viewer must not take the first viewer’s grant. Sharing must stay off after loss of the grant. Repeat a capture over the relay as well as direct QUIC.

## Check device switching and video

- On a controlling Mac, select a microphone and camera in **Session Controls**. Confirm the preview and meter change without a reconnect. Switch the system input while **Default** is selected, then repeat with a pinned microphone. Disconnect a pinned USB device and check it never silently switches to another input.
- On iPhone and iPad, switch between front and back cameras during standby and capture. Rotate the device. Check that vertical video keeps its proportions. Try switching to and from a headset in **Microphone Input** while the level meter is active. Check the audio path after the last reader closes and reopens.
- With the iPad connected, preview ScreenSwoop Camera in Photo Booth. Check for a live picture after a camera flip and after closing and reopening Photo Booth. If upgrading, choose **Update Camera Extension** and verify that build 116 or later is active before testing.
- In **Sound → Input** on the mini, select **ScreenSwoop Microphone**. Record in Voice Memos, move AirPods between the Mac and iPad, and check that a moving window and remote clicks continue to work. Recheck the Mac’s input after each handoff. Repeat with QuickTime explicitly using ScreenSwoop Microphone to isolate system input changes. Restore your original input when finished.
- On the mini, check that the virtual device publishes 1280 × 720 at 30 fps. A compatible client should show fresh motion after a switch, with no persistent freeze or stale picture. Repeat at reduced bandwidth, then stop sharing and confirm black output. See the [loopback checks](build-and-release.md#2-screenswoop-direct-developer-id--notarization) for a synthetic source.

## Update and remove

1. Disconnect all viewers. With the camera active in `systemextensionsctl list`, use **Check for Updates → Install and Restart** with a newer signed release available. First test an app-only update. After relaunch and cleanup, verify that the extension stays active and there is no replacement request or microphone prompt. Check the QuickTime preview again. A manual Finder replacement does not exercise the updater’s `RENAME_SWAP` path.
2. Leave both inputs allowed. Repeat with the newer components. Bring the main window forward. Expect one automatic camera replacement request and approve it if needed. Verify the new build in `systemextensionsctl list`, then reopen QuickTime and check real frames. If a restart is required or the enabled camera fails to appear, check the recovery guidance. For a failed upgrade, verify that **… → Update Camera Extension** is available after checking again in **Settings → Permissions**.
3. Choose **Not Now** on the microphone offer. Relaunch Direct and verify the same offer stays dismissed. Choose **… → Update Microphone…** in **Settings → Permissions**. Cancel Installer once and verify the old build remains eligible. Retry and complete Installer, then compare the installed driver’s `Contents/Info.plist` build with `ScreenSwoopMicrophoneDriverVersion` in the new app. Check the input meter and verify that the offer is gone.
4. On a separate run, turn both permissions off before the update. Verify no automatic activation or installer offer, and no permission changes. With permissions on, check that missing components and a camera disabled in macOS stay that way. Check that a connected viewer delays the automatic checks until disconnect.
5. In **Settings → Permissions**, choose **Remove Microphone…**. Cancel the administrator prompt and check that the device remains installed with sharing off. Retry and authorize removal. Verify it disappears from Sound settings and other audio resumes. Reinstall once through the toggle, then remove it again.
6. Choose **Deactivate Camera Extension…**, check the device disappears, then reactivate. Quit Direct and move it to the Trash. Confirm deactivation in `systemextensionsctl list` and check the camera is gone. Honor any macOS restart prompt.
