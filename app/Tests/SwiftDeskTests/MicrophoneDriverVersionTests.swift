// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import XCTest
@testable import ScreenSwoopHosting

@MainActor
final class MicrophoneDriverVersionTests: XCTestCase {
    func testInstallationRequiresMatchingBuildOnDiskEvenWhenNoUpgradeIsOffered() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let expected = try XCTUnwrap(InputComponentBuild("2"))
        for build in ["1", "3", "broken"] {
            try fixture.setInstalledVersion(build)
            XCTAssertNotEqual(HostInputSetup.installedMicrophoneBuild(at: fixture.installedDriver), expected)
        }
        try fixture.setInstalledVersion("2", identifier: "example.other.driver")
        XCTAssertNil(HostInputSetup.installedMicrophoneBuild(at: fixture.installedDriver))
        try fixture.setInstalledVersion("2.0")
        XCTAssertEqual(HostInputSetup.installedMicrophoneBuild(at: fixture.installedDriver), expected)
    }

    func testOnlyStrictlyOlderInstalledBuildGetsUpdate() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.setBundledVersion("2.10")

        try fixture.setInstalledVersion("2.9")
        XCTAssertEqual(fixture.updateVersion(), "2.10")
        try fixture.setInstalledVersion("2.10")
        XCTAssertNil(fixture.updateVersion())
        try fixture.setInstalledVersion("02.10.0")
        XCTAssertNil(fixture.updateVersion())
        try fixture.setInstalledVersion("2.11")
        XCTAssertNil(fixture.updateVersion())
    }

    func testMissingInstallerOrInstalledDriverCannotOfferUpdate() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.setBundledVersion("2")
        XCTAssertNil(fixture.updateVersion())

        try fixture.setInstalledVersion("1")
        XCTAssertEqual(fixture.updateVersion(), "2")
        try FileManager.default.removeItem(at: fixture.installer)
        XCTAssertNil(fixture.updateVersion())
    }

    func testDifferentInstalledBundleIdentifierCannotOfferUpdate() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.setBundledVersion("2")
        try fixture.setInstalledVersion("1", identifier: "example.other.driver")
        XCTAssertNil(fixture.updateVersion())
    }

    func testInvalidInstalledBuildsCannotOfferUpdate() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.setBundledVersion("2")
        let invalidBuilds: [Any?] = [nil, 1, "", " 1", "+1", "1.", "1..0", "1b3", "１", "1.0.0.0"]
        for version in invalidBuilds {
            try fixture.setInstalledVersion(version)
            XCTAssertNil(fixture.updateVersion(), "Installed version: \(String(describing: version))")
        }
    }

    func testUnavailableBundledBuildCannotOfferUpdate() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.setInstalledVersion("1")
        XCTAssertNil(fixture.updateVersion())

        for version in [nil, "2b1", "2..0"] {
            try fixture.setBundledVersion(version)
            XCTAssertNil(fixture.updateVersion(), "Bundled version: \(String(describing: version))")
        }
    }
}

private struct Fixture {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    var application: URL { root.appending(path: "ScreenSwoop.app") }
    var installedDriver: URL { root.appending(path: "ScreenSwoopMicrophone.driver") }
    var installer: URL { root.appending(path: "ScreenSwoopMicrophone.pkg") }

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data().write(to: installer)
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: root)
    }

    func setBundledVersion(_ version: String?) throws {
        var info: [String: Any] = [:]
        info["ScreenSwoopMicrophoneDriverVersion"] = version
        try writeInfo(info, for: application)
    }

    func setInstalledVersion(_ version: Any?, identifier: String = "xyz.pan1c.remote.microphone.driver") throws {
        var info: [String: Any] = ["CFBundleIdentifier": identifier]
        info["CFBundleVersion"] = version
        try writeInfo(info, for: installedDriver)
    }

    @MainActor
    func updateVersion() -> String? {
        HostInputSetup.microphoneUpdateVersion(application: application, installedDriver: installedDriver, installer: installer)
    }

    private func writeInfo(_ info: [String: Any], for bundle: URL) throws {
        let contents = bundle.appending(path: "Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try plist.write(to: contents.appending(path: "Info.plist"), options: .atomic)
    }
}
