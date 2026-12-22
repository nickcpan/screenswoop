# Mac App Store Review Notes

ScreenSwoop Store is a sandboxed remote desktop client using public Apple APIs. It connects to a Mac already configured for incoming ScreenSwoop connections. The client supports direct QUIC, optional Bonjour discovery, and end-to-end encrypted relay sessions. Remote screen resizing, keyboard and pointer control, clipboard, and file transfer depend on the remote Mac's advertised capabilities.

The **Learn More** link on the **Connect** page opens the ScreenSwoop documentation in the default browser. The guide explains how to set up incoming connections using the Direct edition on the Mac to be shared. The Store app itself connects as a client and requests no local Screen Recording, Accessibility, or Input Monitoring permission. Local Network permission may be needed for Bonjour and local connections.

The Mac App Store, iPhone and iPad clients request microphone or camera access when the user enables **Share Microphone** or **Share Camera** in **Session Controls**. The Mac App Store client has audio input and camera sandbox entitlements. Only Direct includes the optional host installers. Configure the review Mac before connecting using the [microphone](connecting.md#share-your-microphone) and [camera](connecting.md#share-your-camera) instructions. Check that denying either request leaves screen sharing usable. After granting permission, verify that both devices stay idle until an app on the shared Mac opens the corresponding virtual input. Close the app and confirm capture stops. The toolbar buttons turn off sharing in both the waiting and capturing states.

## Automated audit

Run `make build-store` followed by `make audit-store`. For an archive, run `make archive-store` before `make audit-store`, or pass the archived app path directly to `scripts/audit-store.sh`.

The audit walks the Store and Mobile dependency graphs through Swift Package Manager and XcodeGen, verifies the Store code signature and App Sandbox entitlements, and checks the Store bundle for host module symbols, Direct updater code and resources, private APIs, permission-request symbols, and extra executables. The audit is an engineering check. App Review makes the approval decision.

## App Review handoff

Check distribution rights before submission. The [community license](../LICENSE) covers source and private builds. Only authorized publishers may submit these apps to a store. Include the source license in the app bundle. Review the [App Store end-user license](https://developer.apple.com/help/app-store-connect/manage-app-information/provide-a-custom-license-agreement/) separately from the source license and hosted service terms.

Provide reviewers with a reachable test Mac running ScreenSwoop Direct, its connection address or device ID, and credentials for a test session. If the session uses a relay, include its URL and any required access token in the review notes. Describe where to find **Learn More** and mention that the test Mac provides the capture and input capabilities for the session.

## Manual verification

- Confirm that Store has no **Check for Updates…** menu item or update controls in **Settings → About**. The App Store manages updates.
- Start Store on a clean macOS user account and open **Connect**. Confirm **Learn More** opens the host setup documentation and that the app presents no local screen capture or input permission prompts.
- Connect from Store to Direct on a second Mac. Verify remote keyboard and pointer control and resize the viewer with **Fit to window** enabled.
- With both editions signed by the same team, save a favorite and change the relay address, then verify the changes in the other edition. Confirm that a password saved in one edition does not autofill in the other.
