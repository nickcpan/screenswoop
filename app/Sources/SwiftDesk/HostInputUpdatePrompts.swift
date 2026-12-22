// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import ScreenSwoopCommon
import SwiftUI

/// The main window owns update prompts, even when the user never visits the
/// input settings. The host retains progress across closing/reopening it.
struct HostInputUpdatePrompts: ViewModifier {
    @EnvironmentObject private var core: CoreClient
    @EnvironmentObject private var chrome: WindowChromeState
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openSettings) private var openSettings
    @Environment(\.l10n) private var l10n
    @AppStorage("settingsTab") private var settingsTab = SettingsTab.network
    private enum Notice {
        case cameraNeedsAttention(CameraSetupState)
        case offerMicrophone(String)
        case microphoneFailed(String)
    }

    @State private var notice: Notice?
    @State private var updatingMicrophone = false

    private var canCheck: Bool {
        core.profile.product.hasEmbeddedHost && !core.isPreview && core.connected &&
        core.status?.hostingPaused == false && !core.hasRemoteSession &&
        scenePhase == .active && notice == nil
    }

    func body(content: Content) -> some View {
        content
            // macOS can leave approval pending indefinitely. Wake again
            // when it resolves without polling for the duration of the wait.
            .task(id: canCheck ? core.cameraSetupState == .needsApproval : nil) {
                guard canCheck else { return }
                var resuming = true
                while !Task.isCancelled {
                    if chrome.window?.isKeyWindow == true {
                        if updatingMicrophone, core.hostInputSetupPhase(.microphone)?.isPending != true {
                            updatingMicrophone = false
                            if case .failed(let reason) = core.hostInputSetupPhase(.microphone) {
                                notice = .microphoneFailed(reason)
                                return
                            }
                        }
                        switch core.checkHostInputUpdates(resuming: resuming) {
                        case .waiting: resuming = false
                        case .finished: return
                        case .offerMicrophone(let build): notice = .offerMicrophone(build); return
                        case .cameraNeedsAttention(let state): notice = .cameraNeedsAttention(state); return
                        }
                    } else {
                        resuming = true
                    }
                    do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                }
            }
            .alert(l10n(title), isPresented: Binding(
                get: { notice != nil }, set: { if !$0 { notice = nil } }
            ), presenting: notice) { step in
                switch step {
                case .offerMicrophone(let version):
                    Button(l10n("Open Installer…")) {
                        updatingMicrophone = core.updateMicrophoneDriver(to: version)
                        if !updatingMicrophone { showPermissions() }
                    }
                case .cameraNeedsAttention(.deviceMissing), .cameraNeedsAttention(.needsApproval):
                    Button(l10n("Manage in System Settings…")) {
                        if !core.performCameraSetup(.openSettings) { showPermissions() }
                    }
                default:
                    Button(l10n("Open Settings…")) { showPermissions() }
                }
                Button(l10n("Not Now"), role: .cancel) {}
            } message: { step in
                Text(message(for: step))
            }
    }

    private var title: String {
        if case .offerMicrophone = notice { return "Update ScreenSwoop Microphone?" }
        if case .microphoneFailed = notice { return "Microphone" }
        return "ScreenSwoop Camera needs attention"
    }

    private func message(for step: Notice) -> String {
        switch step {
        case .offerMicrophone:
            return l10n("The installer briefly interrupts audio playback, calls, and recording across all apps on this Mac.")
                + "\n\n" + l10n("You can update it later in Settings → Permissions.")
        case .microphoneFailed(let reason):
            return l10n(reason)
        case .cameraNeedsAttention(.needsApproval):
            return l10n("Turn on ScreenSwoop Camera in System Settings.")
        case .cameraNeedsAttention(.deviceMissing):
            return l10n("The extension is on, but the virtual camera is missing. In System Settings, turn ScreenSwoop Camera off, wait 5 seconds, then turn it back on.")
        case .cameraNeedsAttention(.needsRestart):
            return l10n("The camera extension update needs a restart.")
        default:
            return l10n("Check camera setup in Settings → Permissions.")
        }
    }

    private func showPermissions() {
        settingsTab = .permissions
        openSettings()
    }
}
