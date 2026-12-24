// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import ScreenSwoopCommon
import XCTest
@testable import ScreenSwoopUpdates

private let digest = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
private func manifest(version: String = "1.10.0", minimum: String = "14.0", size: Int = 3,
                      hash: String = digest) -> Data {
    Data("""
    {"version":"\(version)","minimumOS":"\(minimum)","size":\(size),"sha256":"\(hash)","url":"https://example.org"}
    """.utf8)
}

final class UpdateTests: XCTestCase {
    func testStableNumericVersionsAndPinnedAssets() throws {
        let update = try XCTUnwrap(Release.available(in: manifest(), current: "1.9.99"))
        XCTAssertEqual(Release.feed.absoluteString, "https://github.com/nickcpan/screenswoop/releases/latest/download/ScreenSwoop-update.json")
        XCTAssertEqual(update.imageURL.absoluteString, "https://github.com/nickcpan/screenswoop/releases/download/v1.10.0/ScreenSwoop-1.10.0.dmg")
        XCTAssertEqual(update.notesURL.absoluteString, "https://github.com/nickcpan/screenswoop/releases/tag/v1.10.0")
        XCTAssertNil(try Release.available(in: manifest(), current: "1.10.0"))
        XCTAssertNil(try Release.available(in: manifest(), current: "2.0.0"))
    }

    func testRejectsInvalidOrUnsupportedReleases() {
        for version in ["1.10", "v1.10.0", "1.10.0-rc1", "01.10.0", "-1.0.0", "1.10.0/../../", "1..1", "1.2.3.4"] {
            XCTAssertThrowsError(try Release.available(in: manifest(version: version), current: "1.0.0"))
        }
        for data in [Data(), manifest(size: 0), manifest(size: 536870913), manifest(hash: "bad"),
                     manifest(hash: String(repeating: "g", count: 64)), manifest(minimum: "14.x")] {
            XCTAssertThrowsError(try Release.available(in: data, current: "1.0.0"))
        }
        let os = OperatingSystemVersion(majorVersion: 14, minorVersion: 0, patchVersion: 0)
        XCTAssertThrowsError(try Release.available(in: manifest(minimum: "14.0.1"), current: "1.0.0", system: os)) {
            XCTAssertEqual($0 as? UpdateFailure, .requiresOS("14.0.1"))
        }
    }

    func testDownloadIntegrityAndRefusalToMountUnsignedFiles() throws {
        let temp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let release = try XCTUnwrap(Release.available(in: manifest(), current: "1.0.0"))
        try Data("abc".utf8).write(to: temp)
        try release.verify(temp)
        for text in ["abcd", "abd"] {
            try Data(text.utf8).write(to: temp)
            XCTAssertThrowsError(try release.verify(temp))
        }
        try Data("abc".utf8).write(to: temp)
        let installer = Installer(app: temp, team: "TEST123456")
        XCTAssertThrowsError(try installer.prepare(download: temp, release: release)) {
            XCTAssertEqual($0 as? UpdateFailure, .verification)
        }
    }

    func testPersistentPreferencesAndBackoff() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let schedule = UpdateSchedule(defaults: defaults)
        let now = Date()
        XCTAssertTrue(schedule.due(at: now))
        schedule.record(at: now, success: false)
        XCTAssertNil(schedule.lastCheck)
        XCTAssertFalse(schedule.due(at: now.addingTimeInterval(3599)))
        XCTAssertTrue(schedule.due(at: now.addingTimeInterval(3600)))
        schedule.record(at: now, success: true)
        schedule.skipped = "1.10.0"
        let reopened = UpdateSchedule(defaults: try XCTUnwrap(UserDefaults(suiteName: name)))
        XCTAssertEqual(reopened.skipped, "1.10.0")
        XCTAssertFalse(reopened.due(at: now.addingTimeInterval(86399)))
        XCTAssertTrue(reopened.due(at: now.addingTimeInterval(86400)))
        reopened.automatic = false
        XCTAssertFalse(schedule.due(at: now.addingTimeInterval(86401)))
    }

    @MainActor
    func testDirectUpdaterRejectsStoreAtTheSameInstallPath() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = root.appending(path: "ScreenSwoop.app")
        XCTAssertEqual(Installer.bundleName, store.lastPathComponent)
        try FileManager.default.createDirectory(at: store.appending(path: "Contents"), withIntermediateDirectories: true)
        let data = try PropertyListEncoder().encode(["CFBundleIdentifier": "xyz.pan1c.remote.store",
                                                    "CFBundleShortVersionString": "0.1.0"])
        try data.write(to: store.appending(path: "Contents/Info.plist"))
        let staged = try StagedUpdate(app: store)
        try FileManager.default.createDirectory(at: staged.candidate, withIntermediateDirectories: false)
        do {
            try await staged.install(current: "0.1.0") { _ in XCTFail("Store was replaced"); return true }
            XCTFail("Store accepted as Direct")
        } catch { XCTAssertEqual(error as? UpdateFailure, .installation) }
        XCTAssertEqual(try Installer.metadata(store)["CFBundleIdentifier"], "xyz.pan1c.remote.store")
    }

    @MainActor
    func testAtomicInstallRejectsConcurrentChangesAndRollsBackFailedRelaunch() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func writeApp(_ url: URL, _ version: String) throws {
            try FileManager.default.createDirectory(at: url.appending(path: "Contents"), withIntermediateDirectories: true)
            let data = try PropertyListEncoder().encode(["CFBundleIdentifier": Installer.identifier,
                                                       "CFBundleShortVersionString": version])
            try data.write(to: url.appending(path: "Contents/Info.plist"))
        }
        let app = root.appending(path: Installer.bundleName)
        try writeApp(app, "1.0.0")
        let staged = try StagedUpdate(app: app)
        try writeApp(staged.candidate, "2.0.0")
        do {
            try await staged.install(current: "0.9.0") { _ in XCTFail("stale version"); return true }
            XCTFail("stale update permitted")
        } catch { XCTAssertEqual(error as? UpdateFailure, .installation) }
        let other = try StagedUpdate(app: app)
        try writeApp(other.candidate, "3.0.0")
        do {
            try await staged.install(current: "1.0.0") { url in
                XCTAssertEqual(url, app)
                do {
                    try await other.install(current: "2.0.0") { _ in true }
                    XCTFail("concurrent install permitted during relaunch")
                } catch { XCTAssertEqual(error as? UpdateFailure, .installation) }
                return false
            }
            XCTFail("launch failure ignored")
        } catch { XCTAssertEqual(error as? UpdateFailure, .installation) }
        XCTAssertEqual(try Installer.metadata(app)["CFBundleShortVersionString"], "1.0.0")
        try await staged.install(current: "1.0.0") { _ in true }
        XCTAssertEqual(try Installer.metadata(app)["CFBundleShortVersionString"], "2.0.0")
    }

    @MainActor
    func testEmbeddedExtensionTravelsWithSwapRollbackAndCleanup() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appending(path: Installer.bundleName)
        let identifier = Installer.cameraIdentifier
        func write(_ url: URL, version: String, build: String) throws {
            let contents = url.appending(path: "Contents")
            let nested = contents.appending(path: "Library/SystemExtensions/\(identifier).systemextension/Contents")
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            let encoder = PropertyListEncoder()
            try encoder.encode(["CFBundleIdentifier": Installer.identifier, "CFBundleShortVersionString": version])
                .write(to: contents.appending(path: "Info.plist"))
            XCTAssertThrowsError(try Installer.embeddedCamera(in: url))
            try encoder.encode(["CFBundleIdentifier": identifier, "CFBundleExecutable": identifier,
                                "CFBundlePackageType": "SYSX", "CFBundleVersion": build])
                .write(to: nested.appending(path: "Info.plist"))
        }
        func read(_ url: URL) throws -> String? {
            try Installer.metadata(Installer.embeddedCamera(in: url))["CFBundleVersion"]
        }
        try write(app, version: "1.0.0", build: "115")
        let staged = try StagedUpdate(app: app)
        try write(staged.candidate, version: "2.0.0", build: "116")
        do {
            try await staged.install(current: "1.0.0") { _ in false }
            XCTFail("Expected rollback")
        } catch { XCTAssertEqual(error as? UpdateFailure, .installation) }
        XCTAssertEqual(try read(app), "115")
        XCTAssertEqual(try read(staged.candidate), "116")
        try await staged.install(current: "1.0.0") { _ in true }
        XCTAssertEqual(try read(app), "116")
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.candidate.path))
    }

    func testLocalizedUpdateTable() {
        XCTAssertEqual(UpdateStrings(Localization(.simplifiedChinese))("Check for Updates…"), "检查更新…")
        for language in AppLanguage.supported where language != .english {
            XCTAssertNotEqual(UpdateStrings(Localization(language))("Automatically check for updates"), "Automatically check for updates")
        }
    }
}

private final class ReleaseFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let data = url == Release.feed ? manifest() : Data("abc".utf8)
        let status = Int(request.value(forHTTPHeaderField: "FixtureStatus") ?? "") ?? 200
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Length": String(data.count)])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

extension UpdateTests {
    private func fixture(status: Int = 200) -> GitHubReleases {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReleaseFixture.self]
        configuration.httpAdditionalHeaders = ["FixtureStatus": String(status)]
        return GitHubReleases(configuration: configuration)
    }

    func testFeedAndDownload() async throws {
        let client = fixture()
        let result = try await client.check(current: "1.0.0")
        let release = try XCTUnwrap(result)
        let file = try await client.download(release) { _ in }
        defer { try? FileManager.default.removeItem(at: file) }
        try release.verify(file)
    }

    func testUnpublishedAndFailedChecksAreDistinct() async {
        for (status, failure) in [(404, UpdateFailure.unpublished), (503, .check), (429, .check)] {
            do {
                _ = try await fixture(status: status).check(current: "1.0.0")
                XCTFail("HTTP \(status) should not be treated as a successful check")
            } catch {
                XCTAssertEqual(error as? UpdateFailure, failure)
            }
        }
    }
}
