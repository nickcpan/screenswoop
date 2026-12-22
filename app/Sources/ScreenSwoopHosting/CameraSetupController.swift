// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import AppKit
import Combine
import ScreenSwoopCommon
import SwiftDeskHostFull

/// Both host setup views share one activation request. A status refresh can never
/// grant permission, open Settings, or interrupt a request awaiting approval.
@MainActor
final class CameraSetupController {
    typealias Installation = CameraExtensionClient.Installation
    private let installation: () -> Installation
    private let events: (CameraExtensionCommand) -> AsyncStream<CameraExtensionEvent>
    private let available: () -> Bool
    private let openURL: (URL) -> Bool
    private let willChange: () -> Void
    private var installed: Installation?
    private var operation: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var settings = CameraSettings()
    private var publishDeadline: ContinuousClock.Instant?
    private var deviceChanges: AnyCancellable?
    private var activation: CameraExtensionCommand?
    private let publicationWait: Duration

    var checkingStatus: Bool { state == .checking && operation != nil }
    var awaitingApproval: Bool { state == .needsApproval && operation != nil }

    var embeddedVersion: String? {
        guard case .installed(let version) = installation() else { return nil }
        return version
    }
    private(set) var state: CameraSetupState = .checking {
        willSet { if newValue != state { willChange() } }
    }

    convenience init(willChange: @escaping () -> Void) {
        let client = CameraExtensionClient()
        self.init(installation: { client.installation }, events: client.events,
                  available: { VirtualCamera.isAvailable }, openURL: NSWorkspace.shared.open,
                  willChange: willChange)
        deviceChanges = NotificationCenter.default.publisher(for: VirtualCamera.devicesDidChange)
            .sink { [weak self] _ in
                Task { @MainActor in self?.refreshDevice() }
            }
    }

    init(installation: @escaping () -> Installation,
         events: @escaping (CameraExtensionCommand) -> AsyncStream<CameraExtensionEvent>,
         available: @escaping () -> Bool, openURL: @escaping (URL) -> Bool,
         publicationWait: Duration = .seconds(4),
         willChange: @escaping () -> Void = {}) {
        self.installation = installation
        self.events = events
        self.available = available
        self.openURL = openURL
        self.publicationWait = publicationWait
        self.willChange = willChange
    }

    func updateAfterLaunch() -> Bool {
        guard operation == nil, state == .updateAvailable else { return false }
        settings = CameraSettings()
        start(.automaticUpdate)
        return true
    }

    @discardableResult
    func perform(_ action: CameraSetupAction) -> Bool {
        switch action {
        case .openSettings:
            guard [.needsApproval, .disabled, .deviceMissing].contains(state) else { return false }
            return openSettings(automatically: false)
        case .cancelActivation:
            guard activation != nil else { return false }
            cancel()
            return perform(.check)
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
            guard operation == nil, [.ready, .disabled, .deviceMissing, .updateAvailable].contains(state) else { return false }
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
        publishDeadline = nil
        activation = nil
    }

    private func start(_ command: CameraExtensionCommand) {
        publishDeadline = nil
        activation = command.isActivation ? command : nil
        switch command {
        case .status: state = .checking
        case .activate, .automaticUpdate: state = .starting
        case .deactivate: state = .deactivating
        }
        let replies = events(command)
        operation = Task { [weak self] in
            for await reply in replies {
                guard let self, !Task.isCancelled else { return }
                timeout?.cancel()
                timeout = nil
                if reply == .approvalPending {
                    guard command.isActivation else { break }
                    state = .needsApproval
                    if command == .activate { _ = openSettings(automatically: true) }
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

    private func receive(_ reply: CameraExtensionEvent) {
        switch reply {
        case .enabled:
            if activation != nil {
                publishDeadline = .now + publicationWait
            }
            state = .starting
            refreshDevice()
        case .inactive: state = .inactive
        case .disabled: state = .disabled
        case .approvalRequired, .approvalPending:
            state = .needsApproval
            if activation == .activate { _ = openSettings(automatically: true) }
        case .needsRestart: state = .needsRestart
        case .updateAvailable: state = .updateAvailable
        case .failed(let message): state = .failed(message)
        }
    }

    func refreshDevice() {
        // CMIO can report the removal of the old stream while an update is
        // pending. Only the final activation reply starts the publication window.
        guard operation == nil, installed != nil else { return }
        // A system extension can remain enabled even when its CMIO service
        // failed to start during replacement. Wait for the actual device.
        guard [.starting, .ready, .disabled, .deviceMissing].contains(state) else { return }
        if available() {
            state = .ready
            activation = nil
            publishDeadline = nil
        } else if state == .disabled {
            return
        } else if let publishDeadline, .now < publishDeadline {
            return
        } else {
            state = .deviceMissing
            // Launch checks offer recovery in the main window instead of
            // switching apps without explaining the missing device.
            if activation == .activate && NSApp?.isActive == true {
                _ = openSettings(automatically: true)
            }
            activation = nil
        }
    }

    private func openSettings(automatically: Bool) -> Bool {
        if #available(macOS 15, *) {
            return settings.open(automatically: automatically, modern: true, using: openURL)
        }
        return settings.open(automatically: automatically, modern: false, using: openURL)
    }
}
