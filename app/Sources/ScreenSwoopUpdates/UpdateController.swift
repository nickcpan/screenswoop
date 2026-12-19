// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import AppKit
import ScreenSwoopCommon
import SwiftUI

struct UpdateSchedule {
    let defaults: UserDefaults
    var automatic: Bool {
        get { defaults.object(forKey: "updates.automatic") as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: "updates.automatic") }
    }
    var lastCheck: Date? { defaults.object(forKey: "updates.lastCheck") as? Date }
    var skipped: String? {
        get { defaults.string(forKey: "updates.skipped") }
        nonmutating set { defaults.set(newValue, forKey: "updates.skipped") }
    }

    func due(at now: Date) -> Bool {
        guard automatic else { return false }
        guard let next = defaults.object(forKey: "updates.nextCheck") as? Date else { return true }
        return next <= now || next.timeIntervalSince(now) > 86400
    }

    func record(at now: Date, success: Bool) {
        if success { defaults.set(now, forKey: "updates.lastCheck") }
        defaults.set(now.addingTimeInterval(success ? 86400 : 3600), forKey: "updates.nextCheck")
    }
}

@MainActor
public final class UpdateController: NSObject, ObservableObject, NSWindowDelegate {
    enum Phase {
        case checking, current, available(Release), downloading(Release, Double), verifying, ready(Release), installing
        case failed(UpdateFailure)
    }

    @Published private(set) var phase = Phase.checking
    @Published private(set) var lastCheck: Date?
    @Published var automatic: Bool {
        didSet {
            schedule.automatic = automatic
            if automatic { poll() }
            else if window == nil { cancel() }
        }
    }

    let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"
    private let schedule = UpdateSchedule(defaults: .standard)
    private let github = GitHubReleases()
    private let busy: @MainActor () -> Bool
    public typealias Terminate = @MainActor (@escaping @MainActor () async -> Bool) -> Void
    private let terminate: Terminate
    private var timer: Timer?
    private var window: NSWindow?
    private var operation: Task<Void, Never>?
    private var staged: StagedUpdate?
    private var pending: Release?

    public init(busy: @escaping @MainActor () -> Bool, terminate: @escaping Terminate) {
        self.busy = busy
        self.terminate = terminate
        automatic = schedule.automatic
        lastCheck = schedule.lastCheck
        super.init()
    }

    public func start() {
        guard timer == nil, Bundle.main.bundleIdentifier == Installer.identifier else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 900, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(becameActive(_:)),
            name: NSApplication.didBecomeActiveNotification, object: nil)
        poll()
    }

    @objc private func becameActive(_ notification: Notification) { poll() }

    private func poll() {
        guard automatic, window == nil, operation == nil else { return }
        if schedule.due(at: Date()) {
            pending = nil
            check()
        } else if let pending, NSApp.isActive, !busy() {
            phase = .available(pending)
            self.pending = nil
            present()
        }
    }

    public func checkManually() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            return
        }
        pending = nil
        phase = .checking
        present()
        if operation == nil { check() }
    }

    func check() {
        phase = .checking
        operation = Task {
            defer { if !Task.isCancelled { operation = nil } }
            do {
                let release = try await github.check(current: current)
                guard !Task.isCancelled else { return }
                schedule.record(at: Date(), success: true)
                lastCheck = schedule.lastCheck
                if window != nil {
                    phase = release.map(Phase.available) ?? .current
                } else if let release, release.version != schedule.skipped, automatic {
                    if NSApp.isActive, !busy() {
                        phase = .available(release)
                        present()
                    } else {
                        pending = release
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                let failure = error as? UpdateFailure ?? .check
                schedule.record(at: Date(), success: failure != .check)
                lastCheck = schedule.lastCheck
                if window != nil { phase = .failed(failure) }
            }
        }
    }

    func skip(_ release: Release) {
        schedule.skipped = release.version
        close()
    }

    func download(_ release: Release) {
        phase = .downloading(release, 0)
        operation = Task {
            defer { if !Task.isCancelled { operation = nil } }
            do {
                let installer = try await Task.detached(priority: .utility) { try Installer.current() }.value
                try Task.checkCancellation()
                let file = try await github.download(release) { fraction in
                    Task { @MainActor in
                        guard case .downloading(let active, let previous) = self.phase,
                              active == release, fraction > previous else { return }
                        self.phase = .downloading(release, fraction)
                    }
                }
                defer { try? FileManager.default.removeItem(at: file) }
                try Task.checkCancellation()
                phase = .verifying
                let preparation = Task.detached(priority: .utility) {
                    try installer.prepare(download: file, release: release)
                }
                let update = try await withTaskCancellationHandler {
                    try await preparation.value
                } onCancel: { preparation.cancel() }
                try Task.checkCancellation()
                staged = update
                phase = .ready(release)
            } catch {
                guard !Task.isCancelled else { return }
                phase = .failed(error as? UpdateFailure ?? (error is URLError ? .download : .installation))
            }
        }
    }

    var hasSessions: Bool { busy() }

    func install(_ release: Release) {
        guard !busy(), let staged else { return }
        phase = .verifying
        operation = Task {
            defer { if !Task.isCancelled { operation = nil } }
            do {
                // The confirmation window may have been open for hours.
                try await Task.detached(priority: .utility) {
                    try Installer.current().validateCandidate(staged.candidate, release: release)
                }.value
                guard !Task.isCancelled else { return }
                guard !busy() else { phase = .ready(release); return }
                phase = .installing
                window?.standardWindowButton(.closeButton)?.isEnabled = false
                terminate { [self] in
                    defer { self.staged = nil }
                    do {
                        try await staged.install(current: current) { app in
                            let config = NSWorkspace.OpenConfiguration()
                            config.createsNewApplicationInstance = true
                            let launched = try? await NSWorkspace.shared.openApplication(at: app, configuration: config)
                            guard let launched else { return false }
                            return launched.processIdentifier != ProcessInfo.processInfo.processIdentifier && !launched.isTerminated
                        }
                        return true
                    } catch {
                        window?.standardWindowButton(.closeButton)?.isEnabled = true
                        phase = .failed(.installation)
                        return false
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.staged = nil
                phase = .failed(error as? UpdateFailure ?? .installation)
            }
        }
    }

    private func present() {
        let panel = NSWindow(contentViewController: NSHostingController(rootView: UpdatePanel(controller: self).appLocalized()))
        panel.isReleasedWhenClosed = false
        panel.styleMask = [.titled, .closable]
        panel.title = UpdateStrings.current("Software Update")
        panel.delegate = self
        panel.center()
        window = panel
        panel.makeKeyAndOrderFront(nil)
    }

    func close() { window?.close() }

    public func windowWillClose(_ notification: Notification) {
        window = nil
        cancel()
    }

    private func cancel() {
        operation?.cancel()
        operation = nil
        staged = nil
        pending = nil
    }
}
