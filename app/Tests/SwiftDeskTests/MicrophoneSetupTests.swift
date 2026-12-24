// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import ScreenSwoopCommon
import XCTest
@testable import ScreenSwoopHosting

final class MicrophoneSetupTests: XCTestCase {
    @MainActor
    func testRemovalScriptCompilesWithoutRunningIt() async throws {
        let script = try XCTUnwrap(NSAppleScript(source: MicrophoneRemoval.script))
        var error: NSDictionary?
        XCTAssertTrue(script.compileAndReturnError(&error), "\(String(describing: error))")
        XCTAssertNil(HostInputSetup.installer(.camera))
    }

    func testMissingDriverRequiresAnAvailableInstaller() {
        let bundled = HostInputSetup.microphoneStatus(
            deviceAvailable: false, driverInstalled: false, installerAvailable: true
        )
        let unbundled = HostInputSetup.microphoneStatus(
            deviceAvailable: false, driverInstalled: false, installerAvailable: false
        )

        XCTAssertEqual(bundled, .needsInstallation)
        XCTAssertTrue(bundled.canOpenInstaller)
        XCTAssertEqual(unbundled, .unavailable)
        XCTAssertFalse(unbundled.canOpenInstaller)
    }

    func testInstalledDriverCanOnlyBeReloadedWithAnAvailableInstaller() {
        let bundled = HostInputSetup.microphoneStatus(
            deviceAvailable: false, driverInstalled: true, installerAvailable: true
        )
        let unbundled = HostInputSetup.microphoneStatus(
            deviceAvailable: false, driverInstalled: true, installerAvailable: false
        )

        XCTAssertEqual(bundled, .microphoneNeedsReload(installerAvailable: true))
        XCTAssertTrue(bundled.canOpenInstaller)
        XCTAssertEqual(unbundled, .microphoneNeedsReload(installerAvailable: false))
        XCTAssertFalse(unbundled.canOpenInstaller)
    }

    func testRegisteredDeviceClosesSetupActions() {
        for driverInstalled in [false, true] {
            for installerAvailable in [false, true] {
                let status = HostInputSetup.microphoneStatus(
                    deviceAvailable: true, driverInstalled: driverInstalled, installerAvailable: installerAvailable
                )

                XCTAssertEqual(status, .ready)
                XCTAssertFalse(status.canOpenInstaller)
            }
        }
    }
}
