// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import Foundation
import ScreenSwoopCommon

@MainActor
final class HostInputPermissionSetup {
    enum Phase: Equatable {
        case confirmMicrophone
        case installer, removing
        case waiting
        case failed(String)

        var isPending: Bool {
            if case .failed = self { return false }
            return true
        }
    }

    private let status: (IncomingPermission) -> HostInputStatus
    private let cameraState: () -> CameraSetupState
    private let cameraAction: (CameraSetupAction) -> Bool
    private let openInstaller: (IncomingPermission) async -> HostInputInstaller?
    private let enable: (IncomingPermission) -> Void
    private let onChange: () -> Void
    private let pollInterval: Duration
    private let timeout: Duration
    private var tasks: [IncomingPermission: Task<Void, Never>] = [:]
    private var timeouts: [IncomingPermission: Task<Void, Never>] = [:]
    // Cancelling our intent does not terminate Installer.app. Keep tracking
    // that instance so its receipt cannot satisfy a subsequent attempt.
    private var launching = Set<IncomingPermission>()
    private var installers: [IncomingPermission: HostInputInstaller] = [:]
    private var ownsCameraActivation = false
    private(set) var phases: [IncomingPermission: Phase] = [:] {
        didSet { if oldValue != phases { onChange() } }
    }

    init(status: @escaping (IncomingPermission) -> HostInputStatus,
         cameraState: @escaping () -> CameraSetupState,
         cameraAction: @escaping (CameraSetupAction) -> Bool,
         openInstaller: @escaping (IncomingPermission) async -> HostInputInstaller?,
         enable: @escaping (IncomingPermission) -> Void,
         pollInterval: Duration = .milliseconds(350),
         timeout: Duration = .seconds(600),
         onChange: @escaping () -> Void = {}) {
        self.status = status
        self.cameraState = cameraState
        self.cameraAction = cameraAction
        self.openInstaller = openInstaller
        self.enable = enable
        self.pollInterval = pollInterval
        self.timeout = timeout
        self.onChange = onChange
    }

    func begin(_ permission: IncomingPermission) {
        guard phases[permission]?.isPending != true else { return }
        if permission == .microphone {
            let current = status(permission)
            if current == .ready {
                phases[permission] = nil
                enable(permission)
            } else if current.canOpenInstaller {
                phases[permission] = .confirmMicrophone
            } else {
                fail(permission, "Install ScreenSwoop Microphone on this Mac.")
            }
        } else if permission == .camera {
            if cameraState() == .ready, status(permission) == .ready {
                phases[permission] = nil
                enable(permission)
            } else {
                run(permission)
            }
        }
    }

    func confirmMicrophone() {
        guard phases[.microphone] == .confirmMicrophone else { return }
        run(.microphone)
    }

    /// An upgrade never grants permission. A live old driver is not proof
    /// that Installer finished replacing it.
    @discardableResult
    func updateMicrophone(to build: String, busy: @escaping () -> Bool,
                          ifNeeded update: @escaping () -> String?) -> Bool {
        guard phases[.microphone]?.isPending != true, update() == build else { return false }
        guard !installerRunning(.microphone) else {
            fail(.microphone, "Finish installation and close Installer.")
            return false
        }
        guard !busy() else {
            fail(.microphone, "End remote sessions before updating the microphone driver.")
            return false
        }
        run(.microphone, upgrade: (build, busy, update))
        return true
    }

    func cancel(_ permission: IncomingPermission) {
        tasks.removeValue(forKey: permission)?.cancel()
        timeouts.removeValue(forKey: permission)?.cancel()
        phases[permission] = nil
        if permission == .camera, ownsCameraActivation {
            ownsCameraActivation = false
            _ = cameraAction(.cancelActivation)
        }
    }

    private func fail(_ permission: IncomingPermission, _ message: String) {
        cancel(permission)
        phases[permission] = .failed(message)
    }

    private typealias Upgrade = (build: String, busy: () -> Bool, needed: () -> String?)

    private func run(_ permission: IncomingPermission, upgrade: Upgrade? = nil) {
        phases[permission] = .waiting
        timeouts[permission] = Task { [weak self, timeout] in
            do { try await Task.sleep(for: timeout) } catch { return }
            guard !Task.isCancelled else { return }
            self?.fail(permission, "Setup timed out. Try again.")
        }
        tasks[permission] = Task { [weak self] in
            await self?.finishSetup(permission, upgrade: upgrade)
        }
    }

    private func finishSetup(_ permission: IncomingPermission, upgrade: Upgrade?) async {
        var installerFinishedAt: ContinuousClock.Instant?
        var openedSettings = false
        guard !Task.isCancelled else { return }
        if permission == .camera { _ = cameraAction(.check) }
        if let upgrade {
            guard upgrade.needed() == upgrade.build else { cancel(permission); return }
            guard !upgrade.busy() else {
                fail(permission, "End remote sessions before updating the microphone driver.")
                return
            }
            guard await installPackage(permission) else { return }
            installerFinishedAt = .now
        }

        while !Task.isCancelled {
            let current = status(permission)
            let camera = cameraState()
            let ready = current == .ready && (permission == .microphone || camera == .ready)
            if ready {
                if permission == .camera { ownsCameraActivation = false }
                cancel(permission)
                if upgrade == nil { enable(permission) }
                return
            }

            if permission == .microphone && installerFinishedAt == nil {
                guard await installPackage(permission) else { return }
                installerFinishedAt = .now
            } else if permission == .camera {
                switch camera {
                case .inactive, .updateAvailable:
                    let action: CameraSetupAction = camera == .inactive ? .activate : .update
                    guard !ownsCameraActivation, cameraAction(action) else {
                        fail(permission, "Couldn’t complete the camera action. Try again.")
                        return
                    }
                    ownsCameraActivation = true
                case .needsApproval, .disabled, .deviceMissing:
                    if ownsCameraActivation, camera == .deviceMissing {
                        fail(permission, "Couldn’t set up the camera extension.")
                        return
                    }
                    // Approval during activation is opened by the activation controller.
                    if !openedSettings && !ownsCameraActivation {
                        openedSettings = true
                        guard cameraAction(.openSettings) else {
                            fail(permission, "Couldn’t complete the camera action. Try again.")
                            return
                        }
                    }
                case .failed(let detail):
                    fail(permission, detail.isEmpty ? "Couldn’t set up the camera extension." : detail)
                    return
                case .needsRestart:
                    fail(permission, "Restart this Mac to finish applying changes to the camera extension.")
                    return
                case .notInstalled, .requiresUpgrade:
                    fail(permission, "Install a copy of ScreenSwoop Direct that includes the camera extension.")
                    return
                case .ready, .checking, .starting, .deactivating:
                    break
                }
                _ = cameraAction(.poll)
            } else if let installerFinishedAt, .now >= installerFinishedAt + .seconds(15) {
                fail(permission, "ScreenSwoop Microphone didn’t become available. Try again.")
                return
            }

            do { try await Task.sleep(for: pollInterval) } catch { return }
        }
    }

    /// Revocation is synchronous. Never restore a grant after a cancelled or failed
    /// admin prompt, and keep both Home and Settings locked during removal.
    func removeMicrophone(disable: () -> Void, remove: @escaping () async -> Bool) {
        guard phases[.microphone]?.isPending != true else { return }
        guard !installerRunning(.microphone) else {
            fail(.microphone, "Finish installation and close Installer.")
            return
        }
        phases[.microphone] = .removing
        disable()
        tasks[.microphone] = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let removed = await remove()
            guard let self, !Task.isCancelled else { return }
            tasks[.microphone] = nil
            phases[.microphone] = removed ? nil : .failed("Microphone removal didn’t finish. Try again.")
        }
    }

    private func installerRunning(_ permission: IncomingPermission) -> Bool {
        launching.contains(permission) || installers[permission]?.hasExited() == false
    }

    func launchInstaller(_ permission: IncomingPermission) async -> HostInputInstaller? {
        guard permission == .microphone, phases[permission] != .removing, !installerRunning(permission) else { return nil }
        launching.insert(permission)
        defer { launching.remove(permission) }
        let instance = await openInstaller(permission)
        installers[permission] = instance
        return instance
    }

    private func installPackage(_ permission: IncomingPermission) async -> Bool {
        guard !installerRunning(permission) else {
            fail(permission, "Finish installation and close Installer.")
            return false
        }
        phases[permission] = .installer
        let installer = await launchInstaller(permission)
        guard !Task.isCancelled else { return false }
        guard let installer else {
            fail(permission, "Couldn’t open setup. Reinstall ScreenSwoop Direct or the optional component.")
            return false
        }
        while !installer.hasExited() {
            do { try await Task.sleep(for: pollInterval) } catch { return false }
        }
        guard !Task.isCancelled else { return false }
        guard installer.hasInstalledPackage() else {
            fail(permission, "Installation didn’t finish. Try again.")
            return false
        }
        phases[permission] = .waiting
        return true
    }
}
