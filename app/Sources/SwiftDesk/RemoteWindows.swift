// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import AppKit
import Combine
import ScreenSwoopCommon
import SwiftDeskCore
import SwiftUI

/// Capture the form at submission. Other connections can change it before the
/// handshake finishes. Never put credentials in a scene identifier or defaults.
@MainActor
final class RemoteConnectionRequest {
    let peer: String
    let forceRelay: Bool
    fileprivate(set) var recordHost: Bool
    let rememberPassword: Bool
    let useSavedPassword: Bool
    private var password: String

    init(peer: String, password: String, forceRelay: Bool, recordHost: Bool,
         rememberPassword: Bool, useSavedPassword: Bool) {
        self.peer = SavedHosts.normalize(peer)
        self.password = password
        self.forceRelay = forceRelay
        self.recordHost = recordHost
        self.rememberPassword = recordHost && rememberPassword
        self.useSavedPassword = useSavedPassword
    }

    func takePassword() -> String {
        defer { password = "" }
        return password
    }
}

/// App-owned so closing the connection manager leaves all viewers running.
@MainActor
final class RemoteWindows: ObservableObject {
    @Published private(set) var windows: [String: RemoteWindowController] = [:]

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private func key(_ peer: String) -> String {
        let normalized = SavedHosts.normalize(peer).lowercased()
        let suffix = ":\(SwiftDeskProtocol.defaultPort)"
        if normalized.hasSuffix(suffix) {
            let host = normalized.dropLast(suffix.count)
            if !host.contains(":") || host.hasSuffix("]") { return String(host) }
        }
        return normalized
    }

    private func viewer(for peer: String) -> RemoteWindowController? {
        let id = key(peer)
        if let exact = windows[id] { return exact }
        // A direct connection also knows the authenticated device ID. This
        // allows discovery and saved-ID rows to focus that same window.
        return windows.values.first {
            $0.aliases.contains(id) || $0.session.peerDeviceID.map(key) == id
        }
    }

    func contains(_ peer: String) -> Bool { viewer(for: peer) != nil }
    func isConnected(_ peer: String) -> Bool { viewer(for: peer)?.session.sessionReady == true }

    func show(_ peer: String) {
        viewer(for: peer)?.show()
    }

    func forgetPassword(for peer: String, removingHost: Bool) {
        guard let viewer = windows[key(peer)], viewer.request.peer == SavedHosts.normalize(peer) else { return }
        if removingHost { viewer.request.recordHost = false }
        viewer.session.rememberPassword = false
    }

    func open(_ request: RemoteConnectionRequest, core: CoreClient, hosts: SavedHosts) {
        let id = key(request.peer)
        guard !id.isEmpty else { return }
        if let viewer = viewer(for: request.peer) {
            viewer.show()
            return
        }
        let viewer = RemoteWindowController(
            request: request, core: core, hosts: hosts, defaults: defaults, cascade: windows.count,
            owner: self
        )
        windows[id] = viewer
        viewer.show()
    }

    /// Two different direct addresses can turn out to be the same Mac.
    /// Prefer the established session once authentication resolves the alias.
    fileprivate func reuseExistingWindow(for viewer: RemoteWindowController) -> Bool {
        guard let deviceID = viewer.session.peerDeviceID, !deviceID.isEmpty,
              let existing = windows.values.first(where: {
                  $0 !== viewer && $0.session.sessionReady && $0.session.peerDeviceID == deviceID
              }) else { return false }
        existing.aliases.insert(key(viewer.request.peer))
        viewer.close()
        existing.show()
        return true
    }

    fileprivate func remove(_ viewer: RemoteWindowController) {
        windows.removeValue(forKey: key(viewer.request.peer))
    }

    func closeAll() {
        for viewer in Array(windows.values) { viewer.close() }
    }
}

enum RemoteWindowPlacement {
    static let minimumSize = CGSize(width: 380, height: 260)

    /// The first screen is the one containing the connection manager. Prefer
    /// the saved display when it is still attached, even at a negative origin.
    static func frame(saved: CGRect?, lastSize: CGSize?, screens: [CGRect], cascade: Int = 0) -> CGRect {
        let fallback = screens.first ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
        let saved = saved.flatMap { rect in
            rect.origin.x.isFinite && rect.origin.y.isFinite && valid(rect.size) ? rect : nil
        }
        let screen = saved.flatMap { frame in
            screens.filter { $0.intersects(frame) }.max {
                let a = $0.intersection(frame), b = $1.intersection(frame)
                return a.width * a.height < b.width * b.height
            }
        } ?? fallback
        let preferred = saved?.size ?? lastSize.flatMap { valid($0) ? $0 : nil } ?? CGSize(
            width: min(1440, (screen.width * 0.9).rounded()),
            height: min(900, (screen.height * 0.9).rounded())
        )
        let width = min(screen.width, max(minimumSize.width, preferred.width))
        let height = min(screen.height, max(minimumSize.height, preferred.height))
        let offset = CGFloat(cascade % 6) * 24
        let centered = CGPoint(x: (screen.midX - width / 2).rounded() + offset,
                               y: (screen.midY - height / 2).rounded() - offset)
        let origin = saved.flatMap { screen.intersects($0) ? $0.origin : nil } ?? centered
        return CGRect(
            x: min(max(origin.x, screen.minX), screen.maxX - width),
            y: min(max(origin.y, screen.minY), screen.maxY - height),
            width: width, height: height
        )
    }

    private static func valid(_ size: CGSize) -> Bool {
        size.width.isFinite && size.height.isFinite && size.width > 0 && size.height > 0
    }
}

@MainActor
final class RemoteWindowController: NSObject, NSWindowDelegate {
    let window: NSWindow
    let session: RemoteSession
    private let chrome = WindowChromeState()
    fileprivate let request: RemoteConnectionRequest
    fileprivate var aliases = Set<String>()
    private let hosts: SavedHosts
    private let defaults: UserDefaults
    private weak var owner: RemoteWindows?
    private var readyObserver: AnyCancellable?
    private let originalHost: SavedHost?
    private var windowedFrame: CGRect
    private var transitioning = false
    private var minimizeAfterExit = false
    private var didConnect = false
    private var closing = false

    init(request: RemoteConnectionRequest, core: CoreClient, hosts: SavedHosts, defaults: UserDefaults, cascade: Int,
         owner: RemoteWindows) {
        self.request = request
        self.hosts = hosts
        self.defaults = defaults
        self.owner = owner
        session = RemoteSession(core: core)
        let savedHost = hosts.host(for: request.peer)
        originalHost = savedHost
        let primary = NSApp.keyWindow?.screen ?? NSScreen.main
        let screens = [primary].compactMap { $0 } + NSScreen.screens.filter { $0 !== primary }
        windowedFrame = RemoteWindowPlacement.frame(
            saved: savedHost?.windowFrame, lastSize: hosts.lastWindowSize,
            screens: screens.map(\.visibleFrame), cascade: cascade
        )
        window = NSWindow(
            contentRect: windowedFrame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        super.init()
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.collectionBehavior = [.fullScreenPrimary]
        window.minSize = RemoteWindowPlacement.minimumSize
        window.title = savedHost?.displayName ?? request.peer
        chrome.window = window
        let content = RemoteSessionView(
            session: session, windowChrome: chrome, request: request,
            onConnected: { [weak self] in self?.connected() },
            onDisconnect: { [weak self] in self?.close() }
        )
        .tint(DeskStyle.accent)
        .appLocalized()
        let hosting = NSHostingView(rootView: content)
        hosting.sizingOptions = []
        hosting.frame = window.contentRect(forFrameRect: windowedFrame)
        window.contentView = hosting
        window.setFrame(windowedFrame, display: false)
        window.delegate = self
        readyObserver = session.$sessionReady.removeDuplicates().dropFirst().sink { [weak self] ready in
            if !ready { self?.aliases.removeAll() }
            self?.owner?.objectWillChange.send()
        }
    }

    private func connected() {
        guard !closing, owner?.reuseExistingWindow(for: self) != true else { return }
        if request.recordHost && !didConnect {
            hosts.recordConnection(id: request.peer, hostname: session.peerHostname,
                                   forceRelay: request.forceRelay, original: originalHost)
            if hosts.host(for: request.peer) != nil {
                defaults.set(request.peer, forKey: "peerID")
            }
        }
        didConnect = true
        let name = hosts.host(for: request.peer)?.displayName ?? session.peerHostname
        if !name.isEmpty, name != request.peer {
            window.title = "\(name) · \(request.peer)"
        }
    }

    func show() {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Used after an explicit Disconnect, cancellation, or a clean remote end.
    func close() {
        guard !closing else { return }
        window.close()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard session.sessionReady else { return true }
        guard sender.attachedSheet == nil else { return false }
        let preference = defaults.string(forKey: AppLanguage.storageKey).flatMap(AppLanguage.init(rawValue:))
        let l10n = Localization(preference ?? .system)
        let alert = NSAlert()
        alert.messageText = l10n("Close the remote session window?")
        alert.informativeText = l10n("Minimize to keep the session open. You can restore the window from the Dock or menu bar.")
        alert.addButton(withTitle: l10n("Minimize"))
        alert.addButton(withTitle: l10n("Disconnect & Close")).hasDestructiveAction = true
        alert.addButton(withTitle: l10n("Cancel")).keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: sender) { [weak self] response in
            switch response {
            case .alertFirstButtonReturn:
                guard let self else { return }
                if self.window.styleMask.contains(.fullScreen) {
                    self.minimizeAfterExit = true
                    self.chrome.toggleFullScreen()
                } else {
                    self.chrome.minimize()
                }
            case .alertSecondButtonReturn: self?.close()
            default: break
            }
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        guard !closing else { return }
        closing = true
        if didConnect {
            hosts.recordWindowFrame(windowedFrame, for: request.recordHost ? request.peer : nil)
        }
        readyObserver = nil
        session.onSessionClosed = nil
        session.closeSession()
        window.contentView = nil
        owner?.remove(self)
    }

    private func trackWindowedFrame() {
        guard !transitioning, !window.styleMask.contains(.fullScreen), !window.isMiniaturized else { return }
        windowedFrame = window.frame
    }

    func windowDidMove(_ notification: Notification) { trackWindowedFrame() }
    func windowDidResize(_ notification: Notification) { trackWindowedFrame() }

    func window(_ window: NSWindow, willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions)
        -> NSApplication.PresentationOptions {
        [.fullScreen, .autoHideMenuBar, .autoHideToolbar]
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        transitioning = true
        chrome.willEnterFullScreen()
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        transitioning = false
        chrome.didEnterFullScreen()
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        transitioning = true
        chrome.willExitFullScreen()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        transitioning = false
        chrome.didExitFullScreen()
        trackWindowedFrame()
        if minimizeAfterExit {
            minimizeAfterExit = false
            chrome.minimize()
        }
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        transitioning = false
        chrome.didExitFullScreen()
    }

    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        transitioning = false
        minimizeAfterExit = false
        chrome.didEnterFullScreen()
    }
}
