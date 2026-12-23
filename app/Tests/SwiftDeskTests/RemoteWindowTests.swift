// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import AppKit
import SwiftDeskCore
import SwiftDeskHostCore
import SwiftUI
import XCTest
@testable import SwiftDesk

@MainActor
final class RemoteWindowTests: XCTestCase {
    func testRestoreOnSecondaryDisplayAndConstrainAfterUnplug() {
        let laptop = CGRect(x: 0, y: 45, width: 1440, height: 820)
        let external = CGRect(x: -2560, y: 0, width: 2560, height: 1400)
        let saved = CGRect(x: -2400, y: 100, width: 1800, height: 1050)
        XCTAssertEqual(RemoteWindowPlacement.frame(saved: saved, lastSize: nil, screens: [laptop, external]), saved)
        XCTAssertEqual(RemoteWindowPlacement.frame(saved: saved, lastSize: nil, screens: [laptop]), laptop)
        let partiallyVisible = CGRect(x: 900, y: -40, width: 900, height: 600)
        let restored = RemoteWindowPlacement.frame(saved: partiallyVisible, lastSize: nil, screens: [laptop])
        XCTAssertEqual(restored.size, partiallyVisible.size)
        XCTAssertTrue(laptop.contains(restored))
    }

    func testNewWindowsUseLastSizeAndCascade() {
        let display = CGRect(x: 0, y: 30, width: 1920, height: 1050)
        let last = CGSize(width: 950, height: 580)
        let first = RemoteWindowPlacement.frame(saved: nil, lastSize: last, screens: [display])
        let second = RemoteWindowPlacement.frame(saved: nil, lastSize: last, screens: [display], cascade: 1)
        XCTAssertEqual(first.size, last)
        XCTAssertEqual(second.size, last)
        XCTAssertNotEqual(first.origin, second.origin)
        XCTAssertTrue(display.contains(second))
        let invalid = CGRect(x: CGFloat.infinity, y: 0, width: 12, height: 12)
        XCTAssertEqual(RemoteWindowPlacement.frame(saved: invalid, lastSize: last, screens: [display]), first)
    }

    func testSavedFrameFollowsHostAndDoesNotRecreateForgottenMac() throws {
        let name = "RemoteWindowTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let hosts = SavedHosts(defaults: defaults)
        hosts.save(id: "studio.local", name: "Studio", forceRelay: false)
        let frame = CGRect(x: 42, y: 20, width: 860, height: 700)
        hosts.recordWindowFrame(frame, for: "studio.local")
        hosts.save(id: "studio.local", name: "Studio 2", forceRelay: true)
        let privateFrame = CGRect(x: -900, y: 0, width: 820, height: 620)
        hosts.recordWindowFrame(privateFrame, for: nil)
        let reopened = SavedHosts(defaults: defaults)
        XCTAssertEqual(reopened.lastWindowSize, privateFrame.size)
        let studio = try XCTUnwrap(reopened.host(for: "studio.local"))
        XCTAssertEqual(studio.windowFrame, frame)
        reopened.remove(studio)
        reopened.recordWindowFrame(frame, for: "studio.local")
        XCTAssertTrue(SavedHosts(defaults: defaults).hosts.isEmpty)
    }

    func testTwoLiveCanvasesReuseWindowsAndRestoreOnlyWindowedGeometry() async throws {
        _ = NSApplication.shared
        let name = "RemoteWindowTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let core = CoreClient(profile: .syntheticFallback(channel: .appStore), defaults: defaults)
        let hosts = SavedHosts(defaults: defaults)
        let viewers = RemoteWindows(defaults: defaults)
        let leftHost = makeHost("Left")
        let rightHost = makeHost("Right")
        defer {
            viewers.closeAll()
            Task { await leftHost.stop(); await rightHost.stop(); await core.shutdownCore() }
        }
        let left = "127.0.0.1:\(try await leftHost.start())"
        let right = "127.0.0.1:\(try await rightHost.start())"
        core.connect()

        let manager = NSWindow(contentRect: NSRect(x: 10, y: 80, width: 840, height: 600),
                               styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        manager.isReleasedWhenClosed = false
        let chrome = WindowChromeState()
        chrome.window = manager
        manager.contentView = NSHostingView(rootView: ContentView()
            .environmentObject(core).environmentObject(hosts).environmentObject(viewers)
            .environmentObject(HostAccess(core: core, defaults: nil)).environmentObject(chrome))
        manager.makeKeyAndOrderFront(nil)
        defer { manager.orderOut(nil) }
        let original = manager.frame

        viewers.open(request(left), core: core, hosts: hosts)
        viewers.open(request(right), core: core, hosts: hosts)
        let a = try XCTUnwrap(viewers.windows[left])
        let b = try XCTUnwrap(viewers.windows[right])
        XCTAssertFalse(a.window === b.window)
        viewers.open(request(" \(left) "), core: core, hosts: hosts)
        XCTAssertEqual(viewers.windows.count, 2)
        XCTAssertTrue(viewers.windows[left] === a)
        let deadline = ContinuousClock.now + .seconds(6)
        while (!hasCanvas(a.window) || !hasCanvas(b.window)) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertTrue(hasCanvas(a.window), a.session.connectionState)
        XCTAssertTrue(hasCanvas(b.window), b.session.connectionState)
        XCTAssertTrue(viewers.isConnected(left))
        let leftDevice = try XCTUnwrap(a.session.peerDeviceID)
        XCTAssertTrue(viewers.isConnected(leftDevice))
        viewers.open(request(leftDevice), core: core, hosts: hosts)
        XCTAssertEqual(viewers.windows.count, 2)
        XCTAssertTrue(viewers.isConnected(right))
        // Different direct routes can only be identified after the handshake.
        // Once verified, keep the original live window and reuse it immediately.
        let alias = left.replacingOccurrences(of: "127.0.0.1", with: "localhost")
        let leftID = try XCTUnwrap(a.session.sessionID)
        viewers.open(request(alias), core: core, hosts: hosts)
        let aliasDeadline = ContinuousClock.now + .seconds(5)
        while viewers.windows.count > 2, ContinuousClock.now < aliasDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(viewers.isConnected(alias))
        viewers.open(request(alias), core: core, hosts: hosts)
        XCTAssertEqual(viewers.windows.count, 2)
        XCTAssertEqual(a.session.sessionID, leftID)
        XCTAssertTrue(a.window.title.contains("Left"))
        XCTAssertTrue(b.window.title.contains("Right"))
        let rightID = try XCTUnwrap(b.session.sessionID)
        a.window.setFrame(CGRect(x: 130, y: 110, width: 690, height: 430), display: true)
        let resized = a.window.frame
        XCTAssertEqual(manager.frame, original)
        manager.close()
        XCTAssertTrue(a.session.sessionReady)
        XCTAssertTrue(b.session.sessionReady)

        // Frames emitted by AppKit during a full-screen transition must not
        // overwrite the normal window's frame if disconnected mid-transition.
        a.windowWillEnterFullScreen(Notification(name: NSWindow.willEnterFullScreenNotification))
        a.window.setFrame(CGRect(x: 0, y: 0, width: 920, height: 600), display: true)
        a.close()
        XCTAssertFalse(viewers.contains(left))
        XCTAssertFalse(viewers.contains(alias))
        XCTAssertEqual(b.session.sessionID, rightID)
        XCTAssertTrue(hasCanvas(b.window))
        XCTAssertEqual(SavedHosts(defaults: defaults).host(for: left)?.windowFrame, resized)

        viewers.open(request(left), core: core, hosts: hosts)
        let reopened = try XCTUnwrap(viewers.windows[left])
        XCTAssertEqual(reopened.window.frame, resized)
        XCTAssertFalse(reopened === a)
        viewers.closeAll()
        XCTAssertFalse(core.hasRemoteSession)
        XCTAssertTrue(viewers.windows.isEmpty)
    }

    func testPasswordRetryRespectsRemovalWhileWindowIsOpen() async throws {
        _ = NSApplication.shared
        let name = "RemoteWindowTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let profile = AppDistributionProfile(product: .appStore, appDisplayName: "Test",
                                             identityRelativePath: "ScreenSwoop/device-identity.key",
                                             logRelativePath: "ScreenSwoop/screenswoop.log",
                                             keychainService: name, appGroupIdentifier: nil)
        let core = CoreClient(profile: profile, defaults: defaults)
        let hosts = SavedHosts(defaults: defaults)
        let viewers = RemoteWindows(defaults: defaults)
        let host = makeHost("Protected", password: "current")
        let peer = "127.0.0.1:\(try await host.start())"
        defer {
            viewers.closeAll()
            try? core.forgetPassword(for: peer)
            Task { await host.stop(); await core.shutdownCore() }
        }
        core.connect()
        hosts.save(id: peer, name: "Studio", forceRelay: false)
        viewers.open(RemoteConnectionRequest(peer: peer, password: "old", forceRelay: false,
                                             recordHost: true, rememberPassword: true, useSavedPassword: false),
                     core: core, hosts: hosts)
        let viewer = try XCTUnwrap(viewers.windows[peer])
        viewer.window.setContentSize(NSSize(width: 660, height: 460))
        let deadline = ContinuousClock.now + .seconds(5)
        while find(ConnectionPasswordContainerView.self, in: viewer.window.contentView) == nil,
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(viewer.session.passwordRequested)
        let field = try XCTUnwrap(find(ConnectionPasswordContainerView.self, in: viewer.window.contentView))
        let coordinator = try XCTUnwrap(field.activeField.delegate as? ConnectionPasswordField.Coordinator)
        XCTAssertTrue(viewer.session.rememberPassword)
        try core.forgetPassword(for: peer)
        viewers.forgetPassword(for: peer, removingHost: true)
        hosts.remove(try XCTUnwrap(hosts.host(for: peer)))
        XCTAssertFalse(viewer.session.rememberPassword)
        field.activeField.stringValue = "current"
        coordinator.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field.activeField))
        coordinator.onSubmit?()
        let retryDeadline = ContinuousClock.now + .seconds(5)
        while !hasCanvas(viewer.window), ContinuousClock.now < retryDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(hasCanvas(viewer.window), viewer.session.connectionState)
        XCTAssertTrue(viewers.windows[peer] === viewer)
        XCTAssertFalse(core.savedPasswordAccounts.contains(peer))
        XCTAssertNil(defaults.string(forKey: "peerID"))
        viewer.close()
        XCTAssertTrue(SavedHosts(defaults: defaults).hosts.isEmpty)
    }

    func testHostEditAndRemovalWinOverDelayedConnection() throws {
        let hosts = SavedHosts(preview: [])
        hosts.save(id: "1", name: "Studio", forceRelay: true)
        let before = try XCTUnwrap(hosts.host(for: "1"))
        hosts.save(id: "1", name: "New", forceRelay: false)
        hosts.recordConnection(id: "1", hostname: "Remote", forceRelay: true, original: before)
        let updated = try XCTUnwrap(hosts.host(for: "1"))
        XCTAssertFalse(updated.forceRelay)
        XCTAssertEqual(updated.name, "New")
        hosts.remove(updated)
        hosts.recordConnection(id: "1", hostname: "Remote", forceRelay: true, original: before)
        XCTAssertTrue(hosts.hosts.isEmpty)

        // The user may add a Mac with a preferred route during Quick Connect.
        hosts.save(id: "2", name: "Office", forceRelay: true)
        hosts.recordConnection(id: "2", hostname: "Remote", forceRelay: false, original: nil)
        let added = try XCTUnwrap(hosts.host(for: "2"))
        XCTAssertTrue(added.forceRelay)
        XCTAssertNotNil(added.lastConnected)
    }

    private func makeHost(_ name: String, password: String? = nil) -> SwiftDeskHost {
        SwiftDeskHost(configuration: SwiftDeskHostConfiguration(
            identity: DeviceIdentity(), hostName: name, port: 0, password: password,
            runtime: FrameSourceHostRuntime(frameSource: SyntheticFrameSource(width: 480, height: 320)),
            policy: HostPolicy(allowAudio: false, allowInput: false, allowAdaptiveDisplay: false, allowClipboard: false)
        ))
    }

    private func request(_ peer: String) -> RemoteConnectionRequest {
        RemoteConnectionRequest(peer: peer, password: "", forceRelay: false, recordHost: true,
                                rememberPassword: false, useSavedPassword: false)
    }

    private func hasCanvas(_ window: NSWindow) -> Bool {
        find(RemoteCanvasContainerView.self, in: window.contentView) != nil
    }

    private func find<T: NSView>(_ type: T.Type, in view: NSView?) -> T? {
        if let result = view as? T { return result }
        for child in view?.subviews ?? [] {
            if let result = find(type, in: child) { return result }
        }
        return nil
    }
}
