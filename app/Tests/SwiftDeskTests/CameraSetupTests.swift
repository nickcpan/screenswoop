// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import XCTest
import ScreenSwoopCommon
@testable import ScreenSwoopHosting

final class CameraSetupTests: XCTestCase {
    @MainActor
    func testOnlyMatchingEmbeddedCameraIsAccepted() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let client = CameraExtensionClient(application: root, directID: "example.custom.Direct")
        XCTAssertEqual(client.identifier, "example.custom.Direct.camera.extension")
        XCTAssertEqual(client.installation, .absent)
        let contents = root.appending(path: "Contents/Library/SystemExtensions/example.custom.Direct.camera.extension.systemextension/Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = contents.appending(path: "Info.plist")
        var info = ["CFBundleIdentifier": "another.extension", "CFBundlePackageType": "SYSX",
                    "CFBundleExecutable": client.identifier, "CFBundleVersion": "115"]
        try PropertyListEncoder().encode(info).write(to: file)
        XCTAssertEqual(client.installation, .incompatible)
        for await _ in client.events(for: .activate) { XCTFail("Malformed extension submitted") }
        info["CFBundleIdentifier"] = client.identifier
        try PropertyListEncoder().encode(info).write(to: file)
        XCTAssertEqual(client.installation, .installed("115"))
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
    func testApprovalIsStreamedThenCompletedWithoutResubmittingRequests() async {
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
    func testDeviceChangesDuringUpdateWaitForActivation() async {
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
    var installation: CameraExtensionClient.Installation = .installed("111")
    var commands: [CameraExtensionCommand] = []
    var links: [URL] = []
    var available = false
    var deviceChecks = 0
    var replyStream: AsyncStream<CameraExtensionEvent>.Continuation?
    lazy var controller = CameraSetupController(
        installation: { [unowned self] in installation },
        events: { [unowned self] command in
            commands.append(command)
            let channel = AsyncStream<CameraExtensionEvent>.makeStream()
            replyStream = channel.continuation
            return channel.stream
        },
        available: { [unowned self] in
            deviceChecks += 1
            return available
        },
        openURL: { [unowned self] url in links.append(url); return true }
    )

    func reply(_ event: CameraExtensionEvent, expecting state: CameraSetupState) async {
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
