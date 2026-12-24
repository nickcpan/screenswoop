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
        info["CFBundleVersion"] = "115beta"
        try PropertyListEncoder().encode(info).write(to: file)
        XCTAssertEqual(client.installation, .incompatible)
        info["CFBundleVersion"] = "115"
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
    func testStatusCheckAloneDoesNotUpdateAndRestartIsSticky() async {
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
final class HostInputUpdatesTests: XCTestCase {
    private func preferences(camera: Bool = true, microphone: Bool = true, paused: Bool = false) -> HostPreferences {
        HostPreferences(incomingEnabled: !paused, passwordMode: .both, permissions: [
            IncomingPermission.camera.rawValue: camera, IncomingPermission.microphone.rawValue: microphone
        ])
    }

    private func launch(_ h: Harness, camera: Bool = true, microphone: Bool = true) -> HostInputUpdates {
        let suite = h.suite
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return HostInputUpdates(defaults: defaults, preferences: preferences(camera: camera, microphone: microphone),
                                camera: h.controller) { h.microphoneUpdate }
    }

    func testAutomaticReplacementRechecksEnabledStateAndStrictVersionOrder() {
        let update = CameraExtensionCommand.automaticUpdate
        XCTAssertTrue(update.permitsReplacement(existing: "9", enabled: true, incoming: "10"))
        XCTAssertFalse(update.permitsReplacement(existing: "9", enabled: false, incoming: "10"))
        for existing in ["10", "10.0", "11", "unknown"] {
            XCTAssertFalse(update.permitsReplacement(existing: existing, enabled: true, incoming: "10"))
        }
        XCTAssertTrue(CameraExtensionCommand.activate.permitsReplacement(existing: "10", enabled: true, incoming: "10"))
        XCTAssertFalse(CameraExtensionCommand.activate.permitsReplacement(existing: "11", enabled: true, incoming: "10"))
    }

    func testForegroundResumeDiscardsStaleUpdateBeforeSubmittingActivation() async {
        let h = Harness()
        let updates = launch(h, microphone: false)
        XCTAssertEqual(updates.advance(preferences: preferences(), busy: false), .waiting)
        await h.reply(.updateAvailable, expecting: .updateAvailable)
        XCTAssertEqual(updates.advance(preferences: preferences(), busy: false, resuming: true), .waiting)
        await h.reply(.inactive, expecting: .inactive)
        XCTAssertEqual(updates.advance(preferences: preferences(), busy: false), .finished)
        XCTAssertEqual(h.commands, [.status, .status])
    }

    func testResumeWhileOldStatusStillInFlightWaitsForFreshForegroundReply() async {
        for busy in [false, true] {
            let h = Harness()
            let updates = launch(h, microphone: false)
            XCTAssertEqual(updates.advance(preferences: preferences(), busy: false), .waiting)
            XCTAssertEqual(updates.advance(preferences: preferences(), busy: busy, resuming: true), .waiting)
            XCTAssertEqual(h.commands, [.status])
            await h.reply(.updateAvailable, expecting: .updateAvailable)
            XCTAssertEqual(updates.advance(preferences: preferences(), busy: false), .waiting)
            XCTAssertEqual(h.commands, [.status, .status])
            await h.reply(.disabled, expecting: .disabled)
            XCTAssertEqual(updates.advance(preferences: preferences(), busy: false), .finished)
            XCTAssertEqual(h.commands, [.status, .status])
        }
    }

    func testLaunchRequiresPriorOptInAndCannotInstallAnAbsentCamera() async {
        let h = Harness()
        let off = launch(h, camera: false, microphone: false)
        XCTAssertEqual(off.advance(preferences: preferences(), busy: false), .finished)
        for installation in [CameraExtensionClient.Installation.absent, .incompatible] {
            h.installation = installation
            let updates = launch(h)
            h.microphoneUpdate = nil
            XCTAssertEqual(updates.advance(preferences: preferences(), busy: false), .finished)
        }
        XCTAssertEqual(h.commands, [])
        XCTAssertTrue(h.links.isEmpty)
    }

    func testInactiveDisabledPendingOrCurrentCameraIsNeverActivated() async {
        for (event, state): (CameraExtensionEvent, CameraSetupState) in [
            (.inactive, .inactive), (.disabled, .disabled), (.approvalRequired, .needsApproval),
            (.enabled, .ready), (.failed("Unable to check"), .failed("Unable to check"))
        ] {
            let h = Harness()
            h.available = true
            let updates = launch(h, microphone: false)
            XCTAssertEqual(updates.advance(preferences: preferences(), busy: false), .waiting)
            await h.reply(event, expecting: state)
            XCTAssertEqual(updates.advance(preferences: preferences(), busy: false), .finished)
            XCTAssertEqual(h.commands, [.status])
            XCTAssertTrue(h.links.isEmpty)
        }
    }

    func testDefersWhilePausedOrInSessionAndRechecksBeforeReplacement() async {
        let h = Harness()
        let updates = launch(h)
        XCTAssertEqual(updates.advance(preferences: preferences(paused: true), busy: false), .waiting)
        XCTAssertEqual(updates.advance(preferences: preferences(), busy: true), .waiting)
        XCTAssertEqual(h.commands, [])
        XCTAssertEqual(updates.advance(preferences: preferences(), busy: false), .waiting)
        await h.reply(.updateAvailable, expecting: .updateAvailable)
        XCTAssertEqual(updates.advance(preferences: preferences(), busy: true), .waiting)
        XCTAssertEqual(updates.advance(preferences: preferences(), busy: false), .waiting)
        await h.reply(.disabled, expecting: .disabled)
        XCTAssertEqual(updates.advance(preferences: preferences(), busy: false), .offerMicrophone("2"))
        XCTAssertEqual(h.commands, [.status, .status])
    }

    func testRevokingDuringCheckOrChangingEmbeddedVersionPreventsActivation() async {
        for revoke in [true, false] {
            let h = Harness()
            let updates = launch(h)
            XCTAssertEqual(updates.advance(preferences: preferences(), busy: false), .waiting)
            await h.reply(.updateAvailable, expecting: .updateAvailable)
            if !revoke { h.installation = .installed("112") }
            XCTAssertEqual(updates.advance(preferences: preferences(camera: !revoke, microphone: false),
                                           busy: false), .finished)
            XCTAssertEqual(updates.advance(preferences: preferences(), busy: false), .finished)
            XCTAssertEqual(h.commands, [.status])
        }
    }

    func testWaitsForCameraApprovalAndDeviceBeforeOfferingMicrophoneOncePerBuild() async {
        let h = Harness()
        let updates = launch(h)
        func advance() -> HostInputUpdateStep { updates.advance(preferences: preferences(), busy: false) }
        XCTAssertEqual(advance(), .waiting)
        await h.reply(.updateAvailable, expecting: .updateAvailable)
        XCTAssertEqual(advance(), .waiting)
        await h.reply(.approvalPending, expecting: .needsApproval)
        XCTAssertEqual(advance(), .cameraNeedsAttention(.needsApproval))
        XCTAssertTrue(h.links.isEmpty)
        XCTAssertTrue(h.controller.perform(.openSettings))
        await h.reply(.enabled, expecting: .starting)
        XCTAssertEqual(advance(), .waiting)
        h.available = true
        XCTAssertEqual(advance(), .offerMicrophone("2"))
        XCTAssertEqual(h.controller.state, .ready)
        XCTAssertEqual(advance(), .finished)
        XCTAssertEqual(launch(h).advance(preferences: preferences(), busy: false), .finished)
        XCTAssertEqual(h.commands, [.status, .automaticUpdate])
        XCTAssertEqual(h.links.count, 1)

        h.installation = .installed("112")
        h.microphoneUpdate = "3"
        let newer = launch(h)
        XCTAssertEqual(newer.advance(preferences: preferences(), busy: false), .waiting)
        await h.reply(.enabled, expecting: .ready)
        XCTAssertEqual(newer.advance(preferences: preferences(), busy: false), .offerMicrophone("3"))
    }

    func testDeferredCameraApprovalDoesNotBlockMicrophoneOrLoseRestartNotification() async {
        let h = Harness()
        let updates = launch(h)
        func advance() -> HostInputUpdateStep { updates.advance(preferences: preferences(), busy: false) }
        XCTAssertEqual(advance(), .waiting)
        await h.reply(.updateAvailable, expecting: .updateAvailable)
        XCTAssertEqual(advance(), .waiting)
        await h.reply(.approvalPending, expecting: .needsApproval)
        XCTAssertEqual(updates.advance(preferences: preferences(), busy: true), .waiting)
        XCTAssertTrue(h.links.isEmpty)
        XCTAssertEqual(advance(), .cameraNeedsAttention(.needsApproval))
        XCTAssertEqual(advance(), .offerMicrophone("2"))
        XCTAssertEqual(advance(), .finished)
        await h.reply(.needsRestart, expecting: .needsRestart)
        XCTAssertEqual(advance(), .cameraNeedsAttention(.needsRestart))
        XCTAssertEqual(advance(), .finished)
        XCTAssertEqual(h.commands, [.status, .automaticUpdate])
        XCTAssertTrue(h.links.isEmpty)
    }

    func testRevokingDuringApprovalIgnoresLateActivation() async {
        let h = Harness()
        let updates = launch(h)
        XCTAssertEqual(updates.advance(preferences: preferences(), busy: false), .waiting)
        await h.reply(.updateAvailable, expecting: .updateAvailable)
        XCTAssertEqual(updates.advance(preferences: preferences(), busy: false), .waiting)
        await h.reply(.approvalPending, expecting: .needsApproval)
        let old = h.replyStream
        updates.cancel(.camera)
        old?.yield(.enabled)
        await h.reply(.disabled, expecting: .disabled)
        XCTAssertEqual(updates.advance(preferences: preferences(), busy: false), .offerMicrophone("2"))
        XCTAssertEqual(h.commands, [.status, .automaticUpdate, .status])
        XCTAssertEqual(h.deviceChecks, 0)
    }

    func testReportsUpgradeProblemsOnceAndKeepsManualRecoveryAvailable() async {
        for (event, state): (CameraExtensionEvent, CameraSetupState) in [
            (.needsRestart, .needsRestart), (.failed("Denied"), .failed("Denied")), (.enabled, .deviceMissing)
        ] {
            let h = Harness()
            h.publicationWait = .zero
            let updates = launch(h)
            func advance() -> HostInputUpdateStep { updates.advance(preferences: preferences(), busy: false) }
            XCTAssertEqual(advance(), .waiting)
            await h.reply(.updateAvailable, expecting: .updateAvailable)
            XCTAssertEqual(advance(), .waiting)
            await h.reply(event, expecting: state)
            XCTAssertEqual(advance(), .cameraNeedsAttention(state))
            XCTAssertTrue(h.links.isEmpty)
            XCTAssertEqual(advance(), .offerMicrophone("2"))
            XCTAssertEqual(launch(h).advance(preferences: preferences(), busy: false), .finished)
            XCTAssertEqual(h.commands, [.status, .automaticUpdate])
            if state == .failed("Denied") {
                h.controller.perform(.check)
                await h.reply(.updateAvailable, expecting: .updateAvailable)
                XCTAssertTrue(h.controller.perform(.update))
                h.controller.cancel()
            }
        }
    }
}

@MainActor
private final class Harness {
    let suite = "ScreenSwoop.InputUpdates.Tests." + UUID().uuidString
    var microphoneUpdate: String? = "2"
    var installation: CameraExtensionClient.Installation = .installed("111")
    var commands: [CameraExtensionCommand] = []
    var links: [URL] = []
    var available = false
    var publicationWait: Duration = .seconds(4)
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
        openURL: { [unowned self] url in links.append(url); return true },
        publicationWait: publicationWait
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
