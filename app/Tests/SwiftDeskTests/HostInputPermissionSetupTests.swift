// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import XCTest
import ScreenSwoopCommon
@testable import SwiftDesk

@MainActor
final class HostInputPermissionSetupTests: XCTestCase {
    func testMissingEmbeddedExtensionCannotLaunchAnInstallerOrGrant() async {
        let h = Harness()
        h.camera = .ready
        h.setup.begin(.camera)
        await h.wait { h.setup.phases[.camera]?.isPending == false }
        XCTAssertTrue(h.enabled.isEmpty)
        XCTAssertTrue(h.installations.isEmpty)
        XCTAssertEqual(h.actions, [.check])
    }

    func testAlreadyActiveCameraDoesNotSubmitAnotherRequest() {
        let h = Harness()
        h.camera = .ready
        h.cameraState = .ready
        h.setup.begin(.camera)
        XCTAssertEqual(h.enabled, [.camera])
        XCTAssertTrue(h.installations.isEmpty)
        XCTAssertTrue(h.actions.isEmpty)
    }

    func testMicrophoneWaitsForConsentInstallerExitReceiptAndDevice() async {
        let h = Harness()
        h.setup.begin(.microphone)
        XCTAssertEqual(h.setup.phases[.microphone], .confirmMicrophone)
        XCTAssertTrue(h.installations.isEmpty)

        h.setup.confirmMicrophone()
        await h.wait { h.installations == [.microphone] }
        h.receipt = true
        h.microphone = .ready
        await h.ticks()
        XCTAssertTrue(h.enabled.isEmpty)

        h.microphone = .microphoneNeedsReload(installerAvailable: true)
        h.exited = true
        await h.wait { h.setup.phases[.microphone] == .waiting }
        XCTAssertTrue(h.enabled.isEmpty)
        h.microphone = .ready
        await h.wait { h.enabled == [.microphone] }
        XCTAssertNil(h.setup.phases[.microphone])
    }

    func testUpgradeRequiresCurrentOfferAndIdleSessionAtLaunch() async {
        let h = Harness()
        h.microphone = .ready
        XCTAssertFalse(h.requestUpgrade(to: "1"))
        h.busy = true
        XCTAssertFalse(h.requestUpgrade())
        h.busy = false
        XCTAssertTrue(h.requestUpgrade())
        h.busy = true
        await h.wait { h.setup.phases[.microphone]?.isPending == false }
        XCTAssertEqual(h.setup.phases[.microphone], .failed("End remote sessions before updating the microphone driver."))
        h.busy = false
        XCTAssertTrue(h.requestUpgrade())
        h.offer = nil
        await h.wait { h.setup.phases[.microphone] == nil }
        XCTAssertTrue(h.installations.isEmpty)
        XCTAssertTrue(h.enabled.isEmpty)
    }

    func testUpgradeWaitsForVerifiedPackageAndDeviceWithoutRegrantingPermission() async {
        let h = Harness()
        h.microphone = .ready
        XCTAssertTrue(h.requestUpgrade())
        XCTAssertFalse(h.requestUpgrade())
        await h.wait { h.installations == [.microphone] }
        h.receipt = true
        h.offer = nil
        await h.ticks()
        XCTAssertEqual(h.setup.phases[.microphone], .installer)
        h.microphone = .microphoneNeedsReload(installerAvailable: true)
        h.exited = true
        await h.wait { h.setup.phases[.microphone] == .waiting }
        h.microphone = .ready
        await h.wait { h.setup.phases[.microphone] == nil }
        XCTAssertEqual(h.installations, [.microphone])
        XCTAssertTrue(h.enabled.isEmpty)
    }

    func testOldLiveMicrophoneCannotSatisfyCancelledOrUnverifiedUpgrade() async {
        let h = Harness()
        h.microphone = .ready
        XCTAssertTrue(h.requestUpgrade())
        await h.wait { h.installations == [.microphone] }
        h.exited = true
        await h.wait { h.setup.phases[.microphone]?.isPending == false }
        XCTAssertEqual(h.setup.phases[.microphone], .failed("Installation didn’t finish. Try again."))
        XCTAssertTrue(h.enabled.isEmpty)
    }

    func testClosingInstallerWithoutReceiptCannotEnableEvenIfDeviceAppears() async {
        let h = Harness()
        h.setup.begin(.microphone)
        h.setup.confirmMicrophone()
        await h.wait { h.installations == [.microphone] }
        h.exited = true
        h.microphone = .ready
        await h.wait { h.setup.phases[.microphone]?.isPending == false }
        XCTAssertTrue(h.enabled.isEmpty)
        h.receipt = true
        await h.ticks()
        XCTAssertTrue(h.enabled.isEmpty)
    }

    func testCancelWhileInstallerLaunchIsPendingIgnoresLateInstallation() async {
        let h = Harness()
        h.deferInstallerLaunch = true
        h.setup.begin(.microphone)
        h.setup.confirmMicrophone()
        await h.wait { h.launch != nil }
        h.setup.cancel(.microphone)

        h.microphone = .ready
        h.exited = true
        h.receipt = true
        h.launch?.resume(returning: h.installer)
        h.launch = nil
        await h.ticks()
        XCTAssertTrue(h.enabled.isEmpty)
        XCTAssertNil(h.setup.phases[.microphone])
        XCTAssertTrue(h.actions.isEmpty)
    }

    func testCancelledInstallerCannotProvideReceiptForRetry() async {
        let h = Harness()
        h.setup.begin(.microphone)
        h.setup.confirmMicrophone()
        await h.wait { h.installations == [.microphone] }
        h.setup.cancel(.microphone)

        h.setup.begin(.microphone)
        h.setup.confirmMicrophone()
        await h.wait { h.setup.phases[.microphone]?.isPending == false }
        XCTAssertEqual(h.installations, [.microphone], "Installer for the first attempt is still running")
        h.receipt = true
        h.exited = true
        h.microphone = .ready
        await h.ticks()
        XCTAssertTrue(h.enabled.isEmpty)
        h.setup.begin(.microphone)
        XCTAssertEqual(h.enabled, [.microphone], "An explicit fresh action may use the installed device")
    }

    func testManualReloadAndSetupCannotLaunchOverlappingInstallers() async {
        let h = Harness()
        h.deferInstallerLaunch = true
        let reload = Task { await h.setup.launchInstaller(.microphone) }
        await h.wait { h.launch != nil }
        h.setup.begin(.microphone)
        h.setup.confirmMicrophone()
        await h.wait { h.setup.phases[.microphone]?.isPending == false }
        XCTAssertEqual(h.installations, [.microphone])
        h.launch?.resume(returning: h.installer)
        h.launch = nil
        _ = await reload.value
        h.microphone = .ready
        h.receipt = true
        h.exited = true
        await h.ticks()
        XCTAssertTrue(h.enabled.isEmpty)
    }

    func testEmbeddedCameraActivationApprovalAndPublication() async {
        let h = Harness()
        h.cameraState = .inactive
        h.setup.begin(.camera)
        XCTAssertTrue(h.installations.isEmpty)
        await h.wait { h.actions.contains(.activate) }
        XCTAssertTrue(h.enabled.isEmpty)

        h.cameraState = .needsApproval
        h.camera = .ready
        await h.ticks()
        XCTAssertTrue(h.enabled.isEmpty)
        XCTAssertFalse(h.actions.contains(.openSettings))

        h.cameraState = .ready
        await h.wait { h.enabled == [.camera] }
    }

    func testCameraUpdateRequiresNewReadyStateAndCancelEndsActivation() async {
        let h = Harness()
        h.camera = .ready
        h.cameraState = .updateAvailable
        h.setup.begin(.camera)
        await h.wait { h.actions.contains(.update) }
        XCTAssertTrue(h.enabled.isEmpty)

        h.setup.cancel(.camera)
        XCTAssertTrue(h.actions.contains(.cancelActivation))
        h.cameraState = .ready
        await h.ticks()
        XCTAssertTrue(h.enabled.isEmpty)
    }

    func testRemovalRevokesFirstAndBlocksOverlappingSetupEvenOnFailure() async {
        let h = Harness()
        h.microphone = .ready
        var revoked = false
        h.setup.removeMicrophone(disable: { revoked = true }, remove: {
            XCTAssertTrue(revoked)
            return false
        })
        XCTAssertTrue(revoked)
        XCTAssertEqual(h.setup.phases[.microphone], .removing)
        h.setup.begin(.microphone)
        h.setup.removeMicrophone(disable: { XCTFail("Duplicate removal") }, remove: { true })
        await h.wait { h.setup.phases[.microphone]?.isPending == false }
        XCTAssertTrue(h.enabled.isEmpty)
        h.setup.removeMicrophone(disable: {}, remove: { true })
        await h.wait { h.setup.phases[.microphone] == nil }
        XCTAssertTrue(h.enabled.isEmpty)
    }

    func testRemovalCannotRaceAnInstaller() async {
        let h = Harness()
        _ = await h.setup.launchInstaller(.microphone)
        h.setup.removeMicrophone(disable: { XCTFail() }, remove: { XCTFail(); return true })
        XCTAssertEqual(h.setup.phases[.microphone], .failed("Finish installation and close Installer."))
    }

    func testCameraTimeoutAndFailedSetupCannotGrantLater() async {
        let h = Harness(timeout: .milliseconds(25))
        h.cameraState = .inactive
        h.setup.begin(.camera)
        await h.wait { h.actions.contains(.activate) }
        await h.wait { h.setup.phases[.camera]?.isPending == false }
        XCTAssertTrue(h.actions.contains(.cancelActivation))
        h.cameraState = .ready
        h.camera = .ready
        await h.ticks()
        XCTAssertTrue(h.enabled.isEmpty)

        h.cameraState = .failed("")
        h.setup.begin(.camera)
        await h.wait { h.setup.phases[.camera]?.isPending == false }
        h.cameraState = .ready
        await h.ticks()
        XCTAssertTrue(h.enabled.isEmpty)
    }
}

@MainActor
private final class Harness {
    var microphone: HostInputStatus = .needsInstallation
    var camera: HostInputStatus = .needsInstallation
    var cameraState: CameraSetupState = .notInstalled
    var actions: [CameraSetupAction] = []
    var installations: [IncomingPermission] = []
    var enabled: [IncomingPermission] = []
    var deferInstallerLaunch = false
    var launch: CheckedContinuation<HostInputInstaller?, Never>?
    var exited = false
    var receipt = false
    var busy = false
    var offer: String? = "2"

    func requestUpgrade(to version: String = "2") -> Bool {
        setup.updateMicrophone(to: version, busy: { [unowned self] in busy }) { [unowned self] in offer }
    }

    let timeout: Duration

    init(timeout: Duration = .seconds(5)) { self.timeout = timeout }

    var installer: HostInputInstaller {
        HostInputInstaller(hasExited: { [unowned self] in exited },
                           hasInstalledPackage: { [unowned self] in receipt })
    }

    lazy var setup = HostInputPermissionSetup(
        status: { [unowned self] in $0 == .microphone ? microphone : camera },
        cameraState: { [unowned self] in cameraState },
        cameraAction: { [unowned self] action in
            actions.append(action)
            if action == .activate || action == .update { cameraState = .starting }
            return true
        },
        openInstaller: { [unowned self] permission in
            installations.append(permission)
            if deferInstallerLaunch { return await withCheckedContinuation { launch = $0 } }
            return installer
        },
        enable: { [unowned self] in enabled.append($0) },
        pollInterval: .milliseconds(2),
        timeout: timeout
    )

    func wait(until check: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = ContinuousClock.now + .seconds(1)
        while !check() && .now < deadline {
            try? await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertTrue(check(), file: file, line: line)
    }

    func ticks() async { try? await Task.sleep(for: .milliseconds(15)) }
}
