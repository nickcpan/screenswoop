// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import AppKit
import ScreenSwoopCommon
import SwiftUI

/// The app-wide setup intent is shared by Home and Settings.
struct HostInputDevicesView: View {
    @EnvironmentObject private var core: CoreClient
    @Environment(\.l10n) private var l10n
    @State private var microphoneStatus: HostInputStatus = .unavailable
    @State private var microphoneUpdate: String?
    @State private var cameraStatus: HostInputStatus = .unavailable

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HostInputDeviceRow(permission: .microphone, status: microphoneStatus, microphoneUpdate: microphoneUpdate)
            Divider()
            HostInputDeviceRow(permission: .camera, status: cameraStatus)
            Text(l10n("Sharing starts off on every connection."))
                .font(DeskStyle.detail)
                .foregroundStyle(.secondary)
        }
        .task {
            refreshDevices()
            // A manual reload or extension replacement can publish the device
            // after focus returns, even without a device-change notification.
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                refreshDevices(cameraAction: .poll)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshDevices()
        }
        .onChange(of: core.hostInputSetupPhase(.microphone)) { _, _ in
            microphoneStatus = core.hostInputStatus(.microphone)
            microphoneUpdate = core.microphoneUpdateVersion
        }
        .onChange(of: core.cameraSetupState) { _, _ in
            cameraStatus = core.hostInputStatus(.camera)
        }
    }

    private func refreshDevices(cameraAction: CameraSetupAction = .check) {
        microphoneStatus = core.hostInputStatus(.microphone)
        microphoneUpdate = core.microphoneUpdateVersion
        cameraStatus = core.hostInputStatus(.camera)
        core.performCameraSetup(cameraAction)
    }
}

private struct HostInputDeviceRow: View {
    let permission: IncomingPermission
    let status: HostInputStatus
    var microphoneUpdate: String?
    @EnvironmentObject private var core: CoreClient
    @EnvironmentObject private var access: HostAccess
    @Environment(\.l10n) private var l10n
    @State private var confirmsAudioInterruption = false
    @State private var requestedUpdate: String?
    @State private var confirmsRemoval = false
    @State private var confirmsReopen = false
    @State private var confirmsDeactivation = false
    @State private var actionFailed = false

    private var isMicrophone: Bool { permission == .microphone }
    private var state: CameraSetupState { core.cameraSetupState }
    private var phase: HostInputPermissionSetup.Phase? { core.hostInputSetupPhase(permission) }
    private var pending: Bool { phase?.isPending == true }
    private var allowed: Bool { core.status?.hostPreferences?.permissions[permission.rawValue] == true }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Toggle(isOn: Binding(
                    get: { allowed },
                    set: {
                        actionFailed = false
                        core.setHostInputPermission(permission, enabled: $0)
                    }
                )) {
                    Label(l10n(permission.title), systemImage: isMicrophone ? "mic" : "video")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(.switch)
                .disabled(!core.connected || core.status?.hostPreferences == nil || (pending && !allowed))
                Group {
                    if hasActions { actions }
                    else { Color.clear }
                }
                .frame(width: 30, height: 22)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(l10n(explanation))
                    .foregroundStyle(actionFailed || setupFailed ? Color.orange : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if isMicrophone, allowed, status == .ready, phase == nil,
                   let sound = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension?input") {
                    Link(l10n("Open Sound Settings…"), destination: sound)
                }
                if pending && phase != .removing {
                    HStack(spacing: 8) {
                        if phase == .confirmMicrophone {
                            Button(l10n("Open Installer…")) { core.confirmHostMicrophoneSetup() }
                        }
                        Button(l10n("Cancel")) { core.cancelHostInputSetup(permission) }
                    }
                    .controlSize(.small)
                }
            }
            .font(DeskStyle.detail)
        }
        .confirmationDialog(l10n("Interrupt audio on this Mac?"), isPresented: $confirmsAudioInterruption,
                            titleVisibility: .visible) {
            Button(l10n("Open Installer…")) {
                if let requestedUpdate {
                    core.updateMicrophoneDriver(to: requestedUpdate)
                } else {
                    Task { actionFailed = !(await core.openHostInputInstaller(.microphone)) }
                }
            }
            Button(l10n("Cancel"), role: .cancel) {}
        } message: {
            Text(l10n("The installer briefly interrupts audio playback, calls, and recording across all apps on this Mac."))
        }
        .confirmationDialog(l10n("Remove ScreenSwoop Microphone?"), isPresented: $confirmsRemoval,
                            titleVisibility: .visible) {
            Button(l10n("Remove Microphone"), role: .destructive) {
                actionFailed = false
                core.removeHostMicrophone()
            }
            Button(l10n("Cancel"), role: .cancel) {}
        } message: {
            Text(l10n("This turns off microphone sharing and removes the device for everyone on this Mac. Audio in other apps will briefly stop."))
        }
        .confirmationDialog(l10n("Quit and reopen ScreenSwoop?"), isPresented: $confirmsReopen,
                            titleVisibility: .visible) {
            Button(l10n("Quit & Reopen")) { access.reopenApp() }
            Button(l10n("Cancel"), role: .cancel) {}
        } message: {
            Text(l10n("Active remote connections will end. ScreenSwoop will reopen and check permissions again."))
        }
        .confirmationDialog(l10n("Deactivate the camera extension?"), isPresented: $confirmsDeactivation,
                            titleVisibility: .visible) {
            Button(l10n("Deactivate Camera Extension"), role: .destructive) {
                core.setHostInputPermission(.camera, enabled: false)
                perform(.deactivate)
            }
            Button(l10n("Cancel"), role: .cancel) {}
        } message: {
            Text(l10n("ScreenSwoop Camera will become unavailable to all apps on this Mac. This will stop any active client camera sharing."))
        }
    }

    private var setupFailed: Bool {
        if case .failed = phase { return true }
        return false
    }

    private var canManageCamera: Bool { [.needsApproval, .disabled, .deviceMissing].contains(state) }
    private var canDeactivate: Bool { [.ready, .disabled, .deviceMissing, .updateAvailable].contains(state) }
    private var canSetUp: Bool {
        guard allowed && !pending && status != .ready && microphoneUpdate == nil else { return false }
        if isMicrophone { return status.canOpenInstaller }
        return state == .inactive
    }

    private var hasMicrophoneDriver: Bool {
        if case .microphoneNeedsReload = status { return true }
        return status == .ready
    }

    private var hasActions: Bool {
        if canSetUp { return true }
        if isMicrophone { return !pending && hasMicrophoneDriver }
        if pending { return canManageCamera }
        return canManageCamera || canDeactivate
    }

    private var actions: some View {
        Menu {
            if canSetUp {
                Button(l10n("Set Up…")) {
                    actionFailed = false
                    core.setHostInputPermission(permission, enabled: true)
                }
            }
            if isMicrophone {
                if allowed, let microphoneUpdate {
                    Button(l10n("Update Microphone…")) {
                        actionFailed = false
                        requestedUpdate = microphoneUpdate
                        confirmsAudioInterruption = true
                    }
                } else if !canSetUp && status == .microphoneNeedsReload(installerAvailable: true) {
                    Button(l10n("Reload Microphone…")) {
                        requestedUpdate = nil
                        confirmsAudioInterruption = true
                    }
                }
                if hasMicrophoneDriver && !pending {
                    Button(l10n("Remove Microphone…"), role: .destructive) { confirmsRemoval = true }
                }
            } else {
                if canManageCamera {
                    Button(l10n("Manage in System Settings…")) { perform(.openSettings) }
                }
                if state == .deviceMissing && access.canRelaunchAutomatically && !pending {
                    Button(l10n("Quit & Reopen…")) { confirmsReopen = true }
                        .disabled(access.busy || !core.connected)
                }
                if state == .updateAvailable && !pending {
                    Button(l10n("Update Camera Extension")) { perform(.update) }
                }
                if canDeactivate && !pending {
                    Button(l10n("Deactivate Camera Extension…"), role: .destructive) { confirmsDeactivation = true }
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .accessibilityLabel(l10n("More Options"))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private var explanation: String {
        if actionFailed {
            return isMicrophone ? "Couldn’t open setup. Reinstall ScreenSwoop Direct or the optional component."
                                : "Couldn’t complete the camera action. Try again."
        }
        switch phase {
        case .failed(let detail): return detail
        case .removing: return "Removing ScreenSwoop Microphone…"
        case .installer: return "Finish installation and close Installer."
        case .confirmMicrophone: return "The installer briefly interrupts audio playback, calls, and recording across all apps on this Mac."
        case .waiting:
            return isMicrophone ? "Waiting for ScreenSwoop Microphone to become available…" : cameraExplanation
        case nil:
            return isMicrophone ? microphoneExplanation : cameraExplanation
        }
    }

    private var microphoneExplanation: String {
        if allowed, microphoneUpdate != nil { return "A microphone driver update is available." }
        switch status {
        case .ready: return "Select ScreenSwoop Microphone in the receiving app. For Voice Memos, choose it in Sound → Input. Check again after switching headphones."
        case .needsInstallation:
            return allowed ? "ScreenSwoop Microphone needs setup." : "Turn on to install ScreenSwoop Microphone."
        case .microphoneNeedsReload(installerAvailable: true): return "ScreenSwoop Microphone is installed but unavailable."
        default: return allowed ? "Install ScreenSwoop Microphone on this Mac."
                                : "Install ScreenSwoop Microphone and turn this on again."
        }
    }

    private var cameraExplanation: String {
        switch state {
        case .notInstalled, .requiresUpgrade:
            return "Install a copy of ScreenSwoop Direct that includes the camera extension."
        case .checking: return "Checking the camera extension…"
        case .inactive: return allowed ? "ScreenSwoop Camera needs setup." : "Turn on to set up ScreenSwoop Camera."
        case .needsApproval: return "Allow the ScreenSwoop camera extension in System Settings."
        case .starting: return "Waiting for ScreenSwoop Camera to become available…"
        case .disabled: return "Turn on ScreenSwoop Camera in System Settings."
        case .deviceMissing: return "The extension is on, but the virtual camera is missing. In System Settings, turn ScreenSwoop Camera off, wait 5 seconds, then turn it back on."
        case .ready: return "In the app receiving video, select ScreenSwoop Camera."
        case .updateAvailable: return "An update is available for the camera extension."
        case .deactivating: return "Deactivating the camera extension…"
        case .needsRestart: return "Restart this Mac to finish applying changes to the camera extension."
        case .failed(let detail): return detail.isEmpty ? "Couldn’t set up the camera extension." : detail
        }
    }

    private func perform(_ action: CameraSetupAction) {
        actionFailed = !core.performCameraSetup(action)
    }
}
