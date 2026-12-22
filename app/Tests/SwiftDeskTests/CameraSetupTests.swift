// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import XCTest
import ScreenSwoopCommon
@testable import ScreenSwoopHosting

final class CameraSetupTests: XCTestCase {
    func testApprovalPromptArrivesWhileTheHelperIsStillWaiting() throws {
        let pipe = Pipe()
        let pending = expectation(description: "Prompt before closing the pipe")
        let done = expectation(description: "Activation finished")
        DispatchQueue.global().async {
            do {
                try CameraHelperDecoder.readEvents(from: pipe.fileHandleForReading) { event in
                    switch event {
                    case .approvalPending: pending.fulfill()
                    case .enabled: done.fulfill()
                    default: XCTFail("Unexpected IPC message: \(event)")
                    }
                }
            } catch { XCTFail("Pipe read failed: \(error)") }
        }
        let writer = pipe.fileHandleForWriting
        defer { try? writer.close() }
        try writer.write(contentsOf: JSONEncoder().encode(CameraHelperEvent.approvalPending) + Data([10]))
        wait(for: [pending], timeout: 2)
        try writer.write(contentsOf: JSONEncoder().encode(CameraHelperEvent.enabled) + Data([10]))
        wait(for: [done], timeout: 2)
    }

    func testPipeFramesCanBeSplitOrCoalesced() throws {
        var decoder = CameraHelperDecoder()
        let events: [CameraHelperEvent] = [.approvalPending, .failed("设备\n尚未就绪")]
        let data = try events.reduce(into: Data()) { bytes, event in
            bytes.append(try JSONEncoder().encode(event))
            bytes.append(10)
        }
        XCTAssertEqual(try decoder.append(data.prefix(3)), [])
        XCTAssertEqual(try decoder.append(data.dropFirst(3)), events)
        XCTAssertThrowsError(try decoder.append(Data("bad\n".utf8)))
        var oversized = CameraHelperDecoder()
        XCTAssertThrowsError(try oversized.append(Data(repeating: 65, count: 4097)))
    }

    func testRejectsOldWindowedManagerWithoutLaunchingIt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let client = CameraHelperClient(bundle: root)
        XCTAssertEqual(client.installation, .absent)
        let contents = root.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = contents.appendingPathComponent("Info.plist")
        var info: [String: Any] = ["CFBundleIdentifier": CameraHelperTrust.identifier,
                                   "CFBundleExecutable": "ScreenSwoopCamera", "CFBundleVersion": "111"]
        func write() throws {
            try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0).write(to: file)
        }
        try write()
        XCTAssertEqual(client.installation, .incompatible)
        info["ScreenSwoopCameraIPCVersion"] = 1
        try write()
        XCTAssertEqual(client.installation, .incompatible)
        info["LSBackgroundOnly"] = true
        try write()
        XCTAssertEqual(client.installation, .incompatible)
        info["ScreenSwoopCameraReportsReaders"] = true
        try write()
        XCTAssertEqual(client.installation, .installed("111"))
    }

    @MainActor
    func testPollingNoticesInstallationWithoutActivatingOrOpeningSettings() async {
        let h = Harness()
        h.installation = .absent
        h.controller.perform(.check)
        XCTAssertEqual(h.controller.state, .notInstalled)
        h.installation = .incompatible
        h.controller.perform(.poll)
        XCTAssertEqual(h.controller.state, .requiresUpgrade)
        XCTAssertTrue(h.commands.isEmpty)
        h.installation = .installed("111")
        h.controller.perform(.poll)
        await h.reply(.approvalRequired, expecting: .needsApproval)
        for _ in 0..<10 { h.controller.perform(.poll) }
        XCTAssertEqual(h.commands, [.status])
        XCTAssertEqual(h.links, [])
        XCTAssertTrue(h.controller.perform(.openSettings))
        XCTAssertEqual(h.links.count, 1)
        XCTAssertFalse(h.controller.perform(.deactivate))
    }

    @MainActor
    func testDisabledExtensionStillOffersManagementAndRemoval() async {
        let h = Harness()
        h.controller.perform(.check)
        await h.reply(.disabled, expecting: .disabled)
        h.controller.perform(.poll)
        XCTAssertEqual(h.controller.state, .disabled)
        XCTAssertTrue(h.links.isEmpty)
        XCTAssertTrue(h.controller.perform(.openSettings))
        XCTAssertTrue(h.controller.perform(.deactivate))
        await h.reply(.inactive, expecting: .inactive)
        XCTAssertEqual(h.commands, [.status, .deactivate])
    }

    @MainActor
    func testEnabledExtensionNeedsRealDeviceAndRecoversAfterSettingsToggle() async {
        let h = Harness()
        h.controller.perform(.check)
        await h.reply(.enabled, expecting: .deviceMissing)
        XCTAssertFalse(h.controller.perform(.activate))
        XCTAssertTrue(h.links.isEmpty)
        XCTAssertTrue(h.controller.perform(.openSettings))
        h.controller.perform(.check)
        await h.reply(.disabled, expecting: .disabled)
        h.available = true
        h.controller.perform(.poll)
        XCTAssertEqual(h.controller.state, .ready)
        XCTAssertEqual(h.commands, [.status, .status])
        XCTAssertEqual(h.links.count, 1)
    }

    @MainActor
    func testApprovalIsStreamedThenCompletedWithoutSpawningMoreHelpers() async {
        let h = Harness()
        h.controller.perform(.check)
        await h.reply(.inactive, expecting: .inactive)
        XCTAssertTrue(h.controller.perform(.activate))
        XCTAssertFalse(h.controller.perform(.activate))
        await h.reply(.approvalPending, expecting: .needsApproval)
        XCTAssertEqual(h.links.count, 1)
        h.controller.perform(.check)
        h.controller.perform(.poll)
        XCTAssertTrue(h.controller.perform(.openSettings))
        XCTAssertEqual(h.links.count, 2)
        await h.reply(.enabled, expecting: .starting)
        h.available = true
        h.controller.perform(.poll)
        XCTAssertEqual(h.controller.state, .ready)
        h.available = false
        h.controller.perform(.poll)
        XCTAssertEqual(h.controller.state, .deviceMissing)
        XCTAssertEqual(h.links.count, 2)
        XCTAssertTrue(h.controller.perform(.deactivate))
        await h.reply(.inactive, expecting: .inactive)
        XCTAssertEqual(h.commands, [.status, .activate, .deactivate])
    }

    @MainActor
    func testDeviceChangesDuringUpdateWaitForTheHelperReply() async {
        let h = Harness()
        h.controller.perform(.check)
        await h.reply(.updateAvailable, expecting: .updateAvailable)
        XCTAssertTrue(h.controller.perform(.update))
        for visible in [true, false] {
            h.available = visible
            h.controller.refreshDevice()
            XCTAssertEqual(h.controller.state, .starting)
        }
        XCTAssertEqual(h.deviceChecks, 0)
        await h.reply(.enabled, expecting: .starting)
        // The state stays .starting while the newly enabled device is published.
        for _ in 0..<200 where h.deviceChecks == 0 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(h.deviceChecks, 1)
        XCTAssertEqual(h.controller.state, .starting)
        h.available = true
        h.controller.refreshDevice()
        XCTAssertEqual(h.controller.state, .ready)
        XCTAssertTrue(h.links.isEmpty)
        XCTAssertEqual(h.commands, [.status, .activate])
    }

    @MainActor
    func testUpdateRequiresExplicitActionAndRestartIsSticky() async {
        let h = Harness()
        h.controller.perform(.check)
        await h.reply(.updateAvailable, expecting: .updateAvailable)
        XCTAssertFalse(h.controller.perform(.activate))
        XCTAssertTrue(h.controller.perform(.update))
        await h.reply(.needsRestart, expecting: .needsRestart)
        h.controller.perform(.check)
        h.controller.perform(.poll)
        XCTAssertEqual(h.controller.state, .needsRestart)
        XCTAssertEqual(h.commands, [.status, .activate])
        XCTAssertTrue(h.links.isEmpty)
    }

    @MainActor
    func testUnexpectedExitAndStaleRepliesCannotGrantAccess() async {
        let h = Harness()
        h.controller.perform(.check)
        let old = h.replyStream
        h.controller.cancel()
        h.controller.perform(.check)
        old?.yield(.enabled)
        h.replyStream?.finish()
        await h.wait(for: .failed(""))
        XCTAssertFalse(h.controller.perform(.activate))
        h.controller.perform(.check)
        await h.reply(.enabled, expecting: .deviceMissing)
        XCTAssertTrue(h.links.isEmpty)
        XCTAssertEqual(h.commands, [.status, .status, .status])
    }
}

@MainActor
private final class Harness {
    var installation: CameraHelperClient.Installation = .installed("111")
    var commands: [CameraHelperCommand] = []
    var links: [URL] = []
    var available = false
    var deviceChecks = 0
    var replyStream: AsyncStream<CameraHelperEvent>.Continuation?
    lazy var controller = CameraSetupController(
        installation: { [unowned self] in installation },
        events: { [unowned self] command in
            commands.append(command)
            let channel = AsyncStream<CameraHelperEvent>.makeStream()
            replyStream = channel.continuation
            return channel.stream
        },
        available: { [unowned self] in
            deviceChecks += 1
            return available
        },
        openURL: { [unowned self] url in links.append(url); return true }
    )

    func reply(_ event: CameraHelperEvent, expecting state: CameraSetupState) async {
        replyStream?.yield(event)
        if event != .approvalPending { replyStream?.finish() }
        await wait(for: state)
    }

    func wait(for state: CameraSetupState) async {
        for _ in 0..<200 where controller.state != state {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(controller.state, state)
    }
}
