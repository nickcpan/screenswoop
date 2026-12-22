// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import AppKit
import ScreenSwoopCommon
import SwiftDeskHostFull

/// Both host setup views share one activation request. A status refresh can never
/// grant permission, open Settings, or interrupt a request awaiting approval.
@MainActor
final class CameraSetupController {
    typealias Installation = CameraHelperClient.Installation
    private let installation: () -> Installation
    private let events: (CameraHelperCommand) -> AsyncStream<CameraHelperEvent>
    private let available: () -> Bool
    private let openURL: (URL) -> Bool
    private let willChange: () -> Void
    private var installed: Installation?
    private var operation: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var settings = CameraSettings()
    private var publishDeadline: ContinuousClock.Instant?
    private var userRequestedActivation = false
    private(set) var state: CameraSetupState = .checking {
        willSet { if newValue != state { willChange() } }
    }

    convenience init(willChange: @escaping () -> Void) {
        let client = CameraHelperClient(bundle: HostInputSetup.manager)
        self.init(installation: { client.installation }, events: client.events,
                  available: { VirtualCamera.isAvailable }, openURL: NSWorkspace.shared.open,
                  willChange: willChange)
    }

    init(installation: @escaping () -> Installation,
         events: @escaping (CameraHelperCommand) -> AsyncStream<CameraHelperEvent>,
         available: @escaping () -> Bool, openURL: @escaping (URL) -> Bool,
         willChange: @escaping () -> Void = {}) {
        self.installation = installation
        self.events = events
        self.available = available
        self.openURL = openURL
        self.willChange = willChange
    }

    @discardableResult
    func perform(_ action: CameraSetupAction) -> Bool {
        switch action {
        case .openSettings:
            guard state == .needsApproval || state == .deviceMissing else { return false }
            return openSettings(automatically: false)
        case .install:
            guard state == .notInstalled || state == .requiresUpgrade else { return false }
            return HostInputSetup.openInstaller(.camera)
        case .check, .poll:
            guard operation == nil, state != .needsRestart else { return true }
            let current = installation()
            let changed = installed != current
            installed = current
            switch current {
            case .absent: state = .notInstalled
            case .incompatible: state = .requiresUpgrade
            case .installed:
                if changed || (action == .check && state != .starting) {
                    start(.status)
                } else {
                    refreshDevice()
                }
            }
        case .activate, .update:
            guard operation == nil,
                  (action == .activate && state == .inactive) || (action == .update && state == .updateAvailable)
            else { return false }
            settings = CameraSettings()
            start(.activate)
        case .deactivate:
            guard operation == nil, [.ready, .deviceMissing, .updateAvailable].contains(state) else { return false }
            start(.deactivate)
        }
        return true
    }

    func cancel() {
        operation?.cancel()
        operation = nil
        timeout?.cancel()
        timeout = nil
        installed = nil
    }

    private func start(_ command: CameraHelperCommand) {
        publishDeadline = nil
        userRequestedActivation = command == .activate
        switch command {
        case .status: state = .checking
        case .activate: state = .starting
        case .deactivate: state = .deactivating
        }
        let replies = events(command)
        operation = Task { [weak self] in
            for await reply in replies {
                guard let self, !Task.isCancelled else { return }
                timeout?.cancel()
                timeout = nil
                if reply == .approvalPending {
                    guard command == .activate else { break }
                    state = .needsApproval
                    _ = openSettings(automatically: true)
                    continue
                }
                operation = nil
                receive(reply)
                return
            }
            guard let self, !Task.isCancelled else { return }
            cancel()
            state = .failed("")
        }
        // Once macOS requests approval, the user decides how long to wait.
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(command == .status ? 15 : 120)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            cancel()
            state = .failed("")
        }
    }

    private func receive(_ reply: CameraHelperEvent) {
        switch reply {
        case .enabled:
            if userRequestedActivation {
                publishDeadline = .now + .seconds(4)
            }
            state = .starting
            refreshDevice()
        case .inactive: state = .inactive
        case .disabled: state = .deviceMissing
        case .approvalRequired, .approvalPending:
            state = .needsApproval
            if userRequestedActivation { _ = openSettings(automatically: true) }
        case .needsRestart: state = .needsRestart
        case .updateAvailable: state = .updateAvailable
        case .failed(let message): state = .failed(message)
        }
    }

    private func refreshDevice() {
        guard state == .starting || state == .ready || state == .deviceMissing else { return }
        if available() {
            state = .ready
            userRequestedActivation = false
            publishDeadline = nil
        } else if let publishDeadline, .now < publishDeadline {
            return
        } else {
            state = .deviceMissing
            if userRequestedActivation && NSApp?.isActive == true { _ = openSettings(automatically: true) }
            userRequestedActivation = false
        }
    }

    private func openSettings(automatically: Bool) -> Bool {
        if #available(macOS 15, *) {
            return settings.open(automatically: automatically, modern: true, using: openURL)
        }
        return settings.open(automatically: automatically, modern: false, using: openURL)
    }
}
