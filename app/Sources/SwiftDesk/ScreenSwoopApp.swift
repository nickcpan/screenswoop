import AppKit
import ScreenSwoopCommon
import SwiftUI

@MainActor
public final class WindowChromeState: ObservableObject {
    @Published private(set) var isFullScreen = false
    @Published var isImmersive = false {
        didSet {
            guard oldValue != isImmersive else { return }
            applyChrome()
        }
    }

    weak var window: NSWindow? {
        didSet {
            titlebarVisibilityObserver = nil
            syncFullScreenState()
            applyChrome()
        }
    }

    private var titlebarVisibilityObserver: NSKeyValueObservation?
    private var isUpdatingTitlebar = false

    func syncFullScreenState() {
        let fullScreen = window?.styleMask.contains(.fullScreen) == true
        if isFullScreen != fullScreen {
            isFullScreen = fullScreen
        }
    }

    func willEnterFullScreen() {
        isFullScreen = true
        // Let AppKit manage its own auto-hidden full-screen titlebar container.
        if let window {
            setTitlebarContainerHidden(false, on: window)
        }
    }

    func didEnterFullScreen() {
        isFullScreen = true
        applyChrome()
    }

    func willExitFullScreen() {
        isFullScreen = false
    }

    func didExitFullScreen() {
        isFullScreen = false
        applyChrome()
    }

    func toggleFullScreen() {
        window?.toggleFullScreen(nil)
    }

    func closeWindow() {
        window?.performClose(nil)
    }

    func minimize() {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        window.miniaturize(nil)
    }

    func applyChrome() {
        applyChromeNow()
        // SwiftUI's toolbar bridge can apply its own window updates on subsequent ticks.
        DispatchQueue.main.async { [weak self] in
            self?.applyChromeNow()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            self?.applyChromeNow()
        }
    }

    private func applyChromeNow() {
        guard let window else { return }
        let fullScreen = window.styleMask.contains(.fullScreen)
        if isImmersive {
            if !fullScreen {
                window.styleMask.insert(.fullSizeContentView)
            }
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.titlebarSeparatorStyle = .none
            window.backgroundColor = .black
            window.toolbar?.isVisible = false
        } else {
            window.titlebarAppearsTransparent = false
            window.titleVisibility = .hidden
            window.titlebarSeparatorStyle = .automatic
            window.backgroundColor = .windowBackgroundColor
            window.toolbar?.isVisible = true
        }
        // In windowed immersive mode, hide the titlebar container so clicks on the
        // remote Mac's top-left Apple/app menu never hit local traffic lights or drag.
        // In full screen, macOS moves the titlebar off-screen into its auto-hide strip.
        let hideWindowedTitlebar = isImmersive && !fullScreen
        setTitlebarContainerHidden(hideWindowedTitlebar, on: window)
    }

    private func setTitlebarContainerHidden(_ hidden: Bool, on window: NSWindow) {
        titlebarVisibilityObserver = nil
        isUpdatingTitlebar = true
        defer { isUpdatingTitlebar = false }
        if let containerView = titlebarContainerView(for: window) {
            containerView.isHidden = hidden
            if hidden {
                titlebarVisibilityObserver = containerView.observe(\.isHidden, options: [.new]) { [weak self, weak window] view, change in
                    guard change.newValue == false else { return }
                    Task { @MainActor [weak self, weak window, weak view] in
                        guard let self, let window, let view,
                              !self.isUpdatingTitlebar,
                              self.isImmersive,
                              !window.styleMask.contains(.fullScreen) else { return }
                        self.isUpdatingTitlebar = true
                        view.isHidden = true
                        self.isUpdatingTitlebar = false
                    }
                }
            }
        }
        for type: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(type)?.isHidden = hidden
        }
    }

    private func titlebarContainerView(for window: NSWindow) -> NSView? {
        var current = window.standardWindowButton(.closeButton)?.superview
        while let view = current {
            if view === window.contentView?.superview || view === window.contentView {
                break
            }
            if String(describing: type(of: view)).contains("TitlebarContainer") {
                return view
            }
            current = view.superview
        }
        if let candidate = window.standardWindowButton(.closeButton)?.superview?.superview,
           candidate !== window.contentView?.superview,
           candidate !== window.contentView,
           String(describing: type(of: candidate)).contains("Titlebar") {
            return candidate
        }
        return nil
    }
}

public struct ScreenSwoopMainScenes: Scene {
    @AppStorage(AppLanguage.storageKey) private var language = AppLanguage.system
    @ObservedObject private var core: CoreClient
    @ObservedObject private var windowChrome: WindowChromeState
    @ObservedObject private var hosts: SavedHosts
    @ObservedObject private var access: HostAccess
    private let appDelegate: ScreenSwoopAppDelegate
    private let aboutAccessory: AnyView?

    public init(
        appDelegate: ScreenSwoopAppDelegate,
        core: CoreClient,
        windowChrome: WindowChromeState,
        hosts: SavedHosts,
        access: HostAccess,
        aboutAccessory: AnyView? = nil
    ) {
        self.appDelegate = appDelegate
        self.core = core
        self.windowChrome = windowChrome
        self.hosts = hosts
        self.access = access
        self.aboutAccessory = aboutAccessory
    }

    public var body: some Scene {
        let name = Localization(language)("ScreenSwoop")
        Window(name, id: "main") {
            ContentView()
                .environmentObject(core)
                .environmentObject(hosts)
                .environmentObject(access)
                .environmentObject(windowChrome)
                .environmentObject(appDelegate.remoteWindows)
                .tint(DeskStyle.accent)
                .background(MainWindowBridge(appDelegate: appDelegate, windowChrome: windowChrome))
                .appLocalized()
        }
        .defaultSize(width: 1040, height: 760)
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))

        MenuBarExtra {
            MenuBarContent(core: core, access: access, remoteWindows: appDelegate.remoteWindows, appDelegate: appDelegate)
                .appLocalized()
        } label: {
            AppIcons.menuBarIcon.accessibilityLabel(name)
        }

        Settings {
            SettingsView(aboutAccessory: aboutAccessory)
                .environmentObject(core)
                .environmentObject(access)
                .tint(DeskStyle.accent)
                .appLocalized()
        }
    }
}

@MainActor
public final class ScreenSwoopAppState: ObservableObject {
    public let core: CoreClient
    public let windowChrome: WindowChromeState
    public let hosts: SavedHosts
    public let access: HostAccess

    public init() {
        let isScreenshot = CommandLine.arguments.contains(where: { $0.hasPrefix("--screenshot-") })
        if isScreenshot {
            CoreClient.shared.isPreview = true
            CoreClient.shared.usePreviewStatus()
        }
        self.core = CoreClient.shared
        self.windowChrome = WindowChromeState()
        self.hosts = isScreenshot ? SavedHosts(preview: []) : SavedHosts(
            preferences: AppDistribution.current.sharedPreferences ?? ClientPreferences(local: .standard),
            directory: AppDistribution.current.sharedIdentityDirectoryURL
        )
        self.access = HostAccess(core: .shared, defaults: isScreenshot ? nil : .standard)
    }
}

@MainActor
public final class ScreenSwoopAppDelegate: NSObject, NSApplicationDelegate {
    public static var onLaunchHook: (@MainActor () -> Void)?

    fileprivate let remoteWindows = RemoteWindows()
    fileprivate weak var mainWindow: NSWindow?
    fileprivate var openMainWindow: OpenWindowAction?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        if Bundle.main.bundleURL.pathExtension != "app",
           let icon = AppIcons.applicationIcon {
            NSApp.applicationIconImage = icon
        }
        guard CommandLine.arguments.contains(where: { $0.hasPrefix("--screenshot-") }) else {
            Task { @MainActor in
                Self.onLaunchHook?()
            }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            let arguments = CommandLine.arguments
            let outputIndex = arguments.firstIndex(of: "--snapshot-output")
            let path = outputIndex.flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
                ?? FileManager.default.currentDirectoryPath + "/build/settings-window.png"
            SettingsSnapshot.save(to: path)
            NSApplication.shared.terminate(nil)
        }
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag || mainWindow?.isVisible != true || mainWindow?.isMiniaturized == true,
              let openMainWindow else { return true }
        showMainWindow(using: openMainWindow)
        return false
    }

    func showMainWindow(using openWindow: OpenWindowAction) {
        if let window = mainWindow, window.isMiniaturized {
            window.deminiaturize(nil)
            window.makeKeyAndOrderFront(nil)
        } else {
            openWindow(id: "main")
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    private var terminating = false
    private static var afterShutdown: (@MainActor () async -> Bool)?

    /// Run the Direct edition's pending action once the host has released its
    /// listening port and display lease. A failed action cancels termination.
    @MainActor
    public static func terminate(afterShutdown action: @escaping @MainActor () async -> Bool) {
        afterShutdown = action
        // AppKit runs a nested event loop for .terminateLater. Enter it outside
        // the updater's main-queue task so the shutdown task below can run.
        // DispatchQueue.main.async would still hold the main queue.
        RunLoop.main.perform { NSApp.terminate(nil) }
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if CoreClient.shared.isPreview { return .terminateNow }
        if !terminating {
            terminating = true
            Task { @MainActor in
                remoteWindows.closeAll()
                await CoreClient.shared.shutdownCore()
                let action = Self.afterShutdown
                Self.afterShutdown = nil
                let shouldQuit = await action?() ?? true
                if !shouldQuit {
                    terminating = false
                    CoreClient.shared.connect()
                }
                sender.reply(toApplicationShouldTerminate: shouldQuit)
            }
        }
        return .terminateLater
    }
}

private struct MenuBarContent: View {
    @ObservedObject var core: CoreClient
    @ObservedObject var access: HostAccess
    @ObservedObject var remoteWindows: RemoteWindows
    let appDelegate: ScreenSwoopAppDelegate
    @Environment(\.openWindow) private var openWindow
    @Environment(\.l10n) private var l10n
    @AppStorage("homePage") private var homePage = HomePage.connect

    var body: some View {
        Button(l10n("Connect to a Mac…")) {
            homePage = .connect
            showMainWindow()
        }
        if core.profile.product.hasEmbeddedHost {
            Button(l10n("Share This Mac…")) {
                homePage = .host
                showMainWindow()
            }
        }
        if !remoteWindows.windows.isEmpty {
            Divider()
            ForEach(remoteWindows.windows.keys.sorted(), id: \.self) { key in
                if let viewer = remoteWindows.windows[key] {
                    Menu(viewer.window.title) {
                        Button(l10n("Show Remote Session")) { viewer.show() }
                        Button(l10n(viewer.session.sessionReady ? "Disconnect" : "Close")) { viewer.close() }
                    }
                }
            }
        }
        Divider()
        if core.profile.product.hasEmbeddedHost, let status = core.status {
            if core.hostRelayStatus == .online { Text(l10n("ID %@", status.id)) }
            Text(l10n(status.hostStatusTitle))
            if let snapshot = access.snapshot {
                Text(l10n(snapshot.summary))
            }
        } else {
            Text(l10n(core.connected ? "Core connected" : "Core offline"))
        }
        Divider()
        Button(l10n("Quit ScreenSwoop")) {
            NSApplication.shared.terminate(nil)
        }
    }

    private func showMainWindow() {
        appDelegate.showMainWindow(using: openWindow)
    }
}

private struct MainWindowBridge: NSViewRepresentable {
    let appDelegate: ScreenSwoopAppDelegate
    let windowChrome: WindowChromeState
    @Environment(\.openWindow) private var openWindow

    func makeNSView(context: Context) -> WindowObserver {
        let view = WindowObserver()
        view.appDelegate = appDelegate
        view.windowChrome = windowChrome
        return view
    }

    func updateNSView(_ view: WindowObserver, context: Context) {
        appDelegate.openMainWindow = openWindow
    }

    final class WindowObserver: NSView {
        weak var appDelegate: ScreenSwoopAppDelegate?
        weak var windowChrome: WindowChromeState?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            appDelegate?.mainWindow = window
            windowChrome?.window = window
        }
    }
}
