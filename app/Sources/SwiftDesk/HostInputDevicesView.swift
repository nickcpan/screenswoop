// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import AppKit
import ScreenSwoopCommon
import SwiftUI

/// Shared by guided host setup and Settings. A controller never needs either component.
struct HostInputDevicesView: View {
    @EnvironmentObject private var core: CoreClient
    @Environment(\.l10n) private var l10n
    @State private var microphoneStatus: HostInputStatus = .unavailable

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(l10n("Only install devices on a Mac that will receive sound or video. You can add them later in Settings → Permissions."))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HostMicrophoneRow(status: microphoneStatus)
            Divider()
            HostCameraRow(
                state: core.cameraSetupState,
                installerAvailable: core.cameraInstallerAvailable
            )
            Text(l10n("Allow each device separately. Changing permissions disconnects current sessions. Sharing starts off on every connection."))
                .font(DeskStyle.detail)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .task {
            core.performCameraSetup(.check)
            while !Task.isCancelled {
                refreshMicrophone()
                do {
                    try await Task.sleep(for: .seconds(2))
                } catch {
                    return
                }
                core.performCameraSetup(.poll)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshMicrophone()
            core.performCameraSetup(.check)
        }
    }

    private func refreshMicrophone() {
        microphoneStatus = core.hostInputStatus(.microphone)
    }
}

private struct HostInputPermissionToggle: View {
    let permission: IncomingPermission
    @EnvironmentObject private var core: CoreClient
    @Environment(\.l10n) private var l10n

    var body: some View {
        Toggle(isOn: Binding(
            get: { core.status?.hostPreferences?.permissions[permission.rawValue] == true },
            set: { core.setHostPreference(permission.rawValue, value: $0) }
        )) {
            Label(l10n(permission.title), systemImage: permission == .microphone ? "mic" : "video")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch)
        .disabled(!core.connected || core.savingHostPreference || core.status?.hostPreferences == nil)
    }
}

private struct HostMicrophoneRow: View {
    let status: HostInputStatus
    @EnvironmentObject private var core: CoreClient
    @Environment(\.l10n) private var l10n
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HostInputPermissionToggle(permission: .microphone)

            VStack(alignment: .leading, spacing: 6) {
                Text(l10n(explanation)).fixedSize(horizontal: false, vertical: true)
                if status.canOpenInstaller {
                    Text(l10n("The installer briefly interrupts audio playback, calls, and recording across all apps on this Mac."))
                        .fixedSize(horizontal: false, vertical: true)
                    Button(l10n(installerTitle)) {
                        failed = !core.openHostInputSetup(.microphone)
                    }
                    .controlSize(.small)
                }
                if failed {
                    Text(l10n("Couldn’t open setup. Reinstall ScreenSwoop Direct or the optional component."))
                        .foregroundStyle(.orange)
                }
            }
            .font(DeskStyle.detail)
            .foregroundStyle(.secondary)
        }
        .onChange(of: status) { _, _ in failed = false }
    }

    private var installerTitle: String {
        status == .needsInstallation ? "Install ScreenSwoop Microphone…" : "Reload Microphone…"
    }

    private var explanation: String {
        switch status {
        case .ready:
            return "In the app receiving audio, select ScreenSwoop Microphone as the input device."
        case .needsInstallation:
            return "After installation, allow a few seconds for the microphone to appear, then reconnect."
        case .microphoneNeedsReload(installerAvailable: true):
            return "If you just installed the microphone, wait a few seconds. If it still hasn’t appeared, reload it using the installer, then reconnect."
        case .microphoneNeedsReload(installerAvailable: false):
            return "The microphone is installed and hasn’t appeared yet. If it’s still missing after a few seconds, use the latest ScreenSwoop Microphone installer."
        case .unavailable, .needsActivation:
            return "This build doesn’t include the installer for this device."
        }
    }
}

private struct HostCameraRow: View {
    let state: CameraSetupState
    let installerAvailable: Bool
    @EnvironmentObject private var core: CoreClient
    @EnvironmentObject private var access: HostAccess
    @Environment(\.l10n) private var l10n
    @State private var confirmsReopen = false
    @State private var confirmsDeactivation = false
    @State private var actionFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HostInputPermissionToggle(permission: .camera)

            VStack(alignment: .leading, spacing: 6) {
                Text(l10n(explanation)).fixedSize(horizontal: false, vertical: true)
                if case .failed(let detail) = state, !detail.isEmpty {
                    Text(l10n(detail)).fixedSize(horizontal: false, vertical: true)
                }
                if let action = primaryAction {
                    Button(l10n(action.title)) { perform(action.command) }
                        .controlSize(.small)
                }
                if state == .deviceMissing && access.canRelaunchAutomatically {
                    Button(l10n("Quit & Reopen…")) { confirmsReopen = true }
                        .controlSize(.small)
                        .disabled(access.busy || !core.connected)
                        .confirmationDialog(
                            l10n("Quit and reopen ScreenSwoop?"),
                            isPresented: $confirmsReopen,
                            titleVisibility: .visible
                        ) {
                            Button(l10n("Quit & Reopen")) { access.reopenApp() }
                            Button(l10n("Cancel"), role: .cancel) {}
                        } message: {
                            Text(l10n("Active remote connections will end. ScreenSwoop will reopen and check permissions again."))
                        }
                }
                if [.ready, .disabled, .deviceMissing, .updateAvailable].contains(state) {
                    Button(l10n("Deactivate Camera Extension…")) { confirmsDeactivation = true }
                        .controlSize(.small)
                        .confirmationDialog(
                            l10n("Deactivate the camera extension?"),
                            isPresented: $confirmsDeactivation,
                            titleVisibility: .visible
                        ) {
                            Button(l10n("Deactivate Camera Extension"), role: .destructive) { perform(.deactivate) }
                            Button(l10n("Cancel"), role: .cancel) {}
                        } message: {
                            Text(l10n("ScreenSwoop Camera will become unavailable to all apps on this Mac. This will stop any active client camera sharing."))
                        }
                }
                if actionFailed {
                    Text(l10n("Couldn’t complete the camera action. Try again."))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(DeskStyle.detail)
            .foregroundStyle(.secondary)
        }
        .onChange(of: state) { _, _ in actionFailed = false }
    }

    private var explanation: String {
        switch state {
        case .notInstalled:
            return installerAvailable
                ? "Install ScreenSwoop Camera on this Mac to set up the camera extension."
                : "This build doesn’t include the installer for this device."
        case .requiresUpgrade:
            guard installerAvailable else { return "This build doesn’t include the installer for this device." }
            return "Install the current version of ScreenSwoop Camera to manage the extension here."
        case .checking:
            return "Checking the camera extension…"
        case .inactive:
            return "Activate the camera extension to make ScreenSwoop Camera available on this Mac."
        case .needsApproval:
            return "Allow the ScreenSwoop camera extension in System Settings."
        case .starting:
            return "Waiting for ScreenSwoop Camera to become available…"
        case .disabled:
            return "Turn on ScreenSwoop Camera in System Settings."
        case .deviceMissing:
            return "The extension is on, but the virtual camera is missing. In System Settings, turn ScreenSwoop Camera off, wait 5 seconds, then turn it back on."
        case .ready:
            return "In the app receiving video, select ScreenSwoop Camera."
        case .updateAvailable:
            return "An update is available for the camera extension."
        case .deactivating:
            return "Deactivating the camera extension…"
        case .needsRestart:
            return "Restart this Mac to finish applying changes to the camera extension."
        case .failed:
            return "Couldn’t set up the camera extension."
        }
    }

    private var primaryAction: (title: String, command: CameraSetupAction)? {
        switch state {
        case .notInstalled where installerAvailable:
            return ("Install ScreenSwoop Camera…", .install)
        case .requiresUpgrade:
            return installerAvailable ? ("Upgrade ScreenSwoop Camera…", .install) : nil
        case .inactive:
            return ("Activate Camera Extension", .activate)
        case .needsApproval, .disabled, .deviceMissing:
            return ("Manage in System Settings…", .openSettings)
        case .updateAvailable:
            return ("Update Camera Extension", .update)
        case .failed:
            return ("Try Again", .check)
        case .notInstalled, .checking, .starting, .ready, .deactivating, .needsRestart:
            return nil
        }
    }

    private func perform(_ action: CameraSetupAction) {
        actionFailed = !core.performCameraSetup(action)
    }
}
