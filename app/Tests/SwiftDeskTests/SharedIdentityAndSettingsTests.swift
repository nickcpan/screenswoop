// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import XCTest
import Darwin
@testable import ScreenSwoopCommon
import SwiftDeskCore
import SwiftDeskClient
import ScreenSwoopHosting
import SwiftDeskHostCore
@testable import SwiftDesk

@MainActor
final class SharedIdentityAndSettingsTests: XCTestCase {
    private var tempDirectories: [URL] = []
    private var defaultSuites: [String] = []

    override func setUpWithError() throws {
        tempDirectories = []
        defaultSuites = []
    }

    override func tearDownWithError() throws {
        let fm = FileManager.default
        for url in tempDirectories {
            try? fm.removeItem(at: url)
        }
        for suite in defaultSuites {
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        tempDirectories = []
        defaultSuites = []
    }

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScreenSwoopSharedTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        tempDirectories.append(url)
        return url
    }

    private func makeSuiteName(_ label: String) -> String {
        let name = "ScreenSwoopTests.\(label).\(UUID().uuidString)"
        defaultSuites.append(name)
        return name
    }

    private func makeDefaults(_ label: String) throws -> UserDefaults {
        try XCTUnwrap(UserDefaults(suiteName: makeSuiteName(label)))
    }

    // MARK: - Shared Device Identity

    func testSharedIdentityIsPersistedAndSharedAcrossApps() throws {
        let sharedDirectory = try makeTempDirectory()
        let first = SharedDeviceIdentityStore.loadOrCreate(in: sharedDirectory)
        let second = SharedDeviceIdentityStore.loadOrCreate(in: sharedDirectory)
        XCTAssertEqual(first.deviceID, second.deviceID)

        let identityURL = sharedDirectory.appendingPathComponent(SharedDeviceIdentityStore.identityFileName)
        let attributes = try FileManager.default.attributesOfItem(atPath: identityURL.path)
        XCTAssertEqual(attributes[.size] as? Int, 32)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
    }

    func testSharedIdentityRegeneratesAfterCorruptFile() throws {
        let sharedDirectory = try makeTempDirectory()
        let identityURL = sharedDirectory.appendingPathComponent(SharedDeviceIdentityStore.identityFileName)
        try Data("corrupt".utf8).write(to: identityURL)

        let identity = SharedDeviceIdentityStore.loadOrCreate(in: sharedDirectory)
        let reloaded = SharedDeviceIdentityStore.loadOrCreate(in: sharedDirectory)
        XCTAssertEqual(identity.deviceID, reloaded.deviceID)
        XCTAssertEqual(reloaded.deviceID.count, 19) // XXXX-XXXX-XXXX-XXXX
        let attributes = try FileManager.default.attributesOfItem(atPath: identityURL.path)
        XCTAssertEqual(attributes[.size] as? Int, 32)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
    }

    func testConcurrentFirstLaunchUsesDirectoryLockWhenFormerLockPathChanges() throws {
        let sharedDirectory = try makeTempDirectory()
        let lockURL = sharedDirectory.appendingPathComponent("device-identity.lock")
        try FileManager.default.createDirectory(at: lockURL, withIntermediateDirectories: true)
        let identityURL = sharedDirectory.appendingPathComponent(SharedDeviceIdentityStore.identityFileName)

        let dirFD = open(sharedDirectory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard dirFD >= 0 else { return XCTFail("Opening the shared directory failed") }
        defer { close(dirFD) }
        guard flock(dirFD, LOCK_EX) == 0 else { return XCTFail("Locking the shared directory failed") }

        final class Results: @unchecked Sendable {
            private let lock = NSLock()
            private var ids: [String] = []

            func append(_ id: String) {
                lock.withLock { ids.append(id) }
            }

            var deviceIDs: [String] { lock.withLock { ids } }
        }
        let results = Results()
        let queue = DispatchQueue(label: "screenswoop.identity.race", attributes: .concurrent)
        let countPerGroup = 8
        func startWorkers() -> DispatchGroup {
            let group = DispatchGroup()
            for _ in 0..<countPerGroup {
                queue.async(group: group) {
                    let identity = SharedDeviceIdentityStore.loadOrCreate(in: sharedDirectory)
                    results.append(identity.deviceID)
                }
            }
            return group
        }

        let firstGroup = startWorkers()
        XCTAssertEqual(firstGroup.wait(timeout: .now() + 0.25), .timedOut)
        try FileManager.default.removeItem(at: lockURL)
        let secondGroup = startWorkers()
        XCTAssertEqual(secondGroup.wait(timeout: .now() + 0.25), .timedOut)
        XCTAssertTrue(results.deviceIDs.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: identityURL.path))

        XCTAssertEqual(flock(dirFD, LOCK_UN), 0)
        XCTAssertEqual(firstGroup.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(secondGroup.wait(timeout: .now() + 5), .success)
        let ids = results.deviceIDs
        XCTAssertEqual(ids.count, countPerGroup * 2)
        XCTAssertEqual(Set(ids).count, 1)
        let persisted = try DeviceIdentity(rawPrivateKey: Data(contentsOf: identityURL))
        XCTAssertEqual(persisted.deviceID, ids.first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: lockURL.path))
    }

    func testAppGroupHelpersAndSyntheticProfile() {
        XCTAssertEqual(ScreenSwoopAppGroup.identifier(teamID: "4UWR8W46FC"), "4UWR8W46FC.screenswoop")
        XCTAssertNil(ScreenSwoopAppGroup.identifier(teamID: nil))
        XCTAssertNil(ScreenSwoopAppGroup.identifier(teamID: ""))

        let profile = AppDistributionProfile.syntheticFallback(channel: .appStore)
        XCTAssertNil(profile.appGroupIdentifier)
        XCTAssertNil(profile.sharedIdentityDirectoryURL)
        XCTAssertNil(profile.sharedPreferences)
        XCTAssertTrue(profile.fallbackIdentityFileURL.path.hasSuffix("ScreenSwoop/device-identity.key"))
    }

    func testSharedClientEditsPreserveUnrelatedChangesAndRejectStaleCredentials() throws {
        let defaults = try makeDefaults("network")
        let directory = try makeTempDirectory()
        let preferences = ClientPreferences(local: defaults)
        let store = NetworkSettingsStore(preferences: preferences, directory: directory, localDefaults: defaults)
        let direct = NetworkSettingsStore(preferences: preferences, directory: directory, localDefaults: defaults)
        let original = store.read()
        var edited = original
        edited.relay = "relay.example.com"
        edited.relayToken = "token"
        edited.directAccessEnabled = false
        XCTAssertEqual(direct.save(edited, changingFrom: original), .applied)
        var stale = original
        stale.lanDiscoveryEnabled = true
        XCTAssertEqual(store.save(stale, changingFrom: original), .applied)
        edited.lanDiscoveryEnabled = true
        XCTAssertEqual(store.read(), edited)
        stale.relayToken = "old-token"
        XCTAssertEqual(store.save(stale, changingFrom: original), .conflict)
        XCTAssertEqual(direct.read(), edited)
        direct.setDirectAccessEnabled(true)
        edited.directAccessEnabled = true
        XCTAssertEqual(store.read(), edited)
    }

    func testClientDiscoveryCannotEnableDirectBroadcastAndRelayUpdatesAreObserved() async throws {
        let suite = makeSuiteName("common")
        let directory = try makeTempDirectory()
        let store = NetworkSettingsStore(preferences: try XCTUnwrap(ClientPreferences(suiteName: suite)),
                                         directory: directory, localDefaults: try makeDefaults("store"))
        let direct = NetworkSettingsStore(preferences: try XCTUnwrap(ClientPreferences(suiteName: suite)),
                                          directory: directory, localDefaults: try makeDefaults("direct"))
        let refreshed = expectation(description: "The background Direct instance observes relay changes")
        let subscription = direct.relayChanges.sink {
            if direct.read().relayToken == "updated" { refreshed.fulfill() }
        }
        defer { subscription.cancel() }
        let draft = NetworkSettings(relay: "relay.example.com", relayToken: "updated", lanDiscoveryEnabled: true)
        XCTAssertEqual(store.save(draft, changingFrom: store.read()), .applied)
        await fulfillment(of: [refreshed], timeout: 2)
        XCTAssertTrue(store.read().lanDiscoveryEnabled)
        XCTAssertFalse(direct.read().lanDiscoveryEnabled)
        XCTAssertEqual(direct.read().relay, draft.relay)
        direct.setDirectAccessEnabled(false)
        XCTAssertTrue(store.read().directAccessEnabled)
    }

    func testSwitchingEditionsPreservesFavoritesAndRecentConnections() throws {
        let suite = makeSuiteName("devices")
        let directory = try makeTempDirectory()
        let store = SavedHosts(preferences: try XCTUnwrap(ClientPreferences(suiteName: suite)), directory: directory)
        let direct = SavedHosts(preferences: try XCTUnwrap(ClientPreferences(suiteName: suite)), directory: directory)
        store.save(id: "1", name: "Office", forceRelay: true, favorite: true)
        direct.recordConnection(id: "2", hostname: "Home", forceRelay: false)
        store.recordConnection(id: "1", hostname: "Mac", forceRelay: true)
        let restored = SavedHosts(preferences: try XCTUnwrap(ClientPreferences(suiteName: suite)), directory: directory)
        XCTAssertEqual(restored.hosts.count, 2)
        XCTAssertEqual(restored.host(for: "1")?.favorite, true)
        XCTAssertEqual(restored.host(for: "2")?.hostname, "Home")
    }

    private func directHost(_ defaults: UserDefaults, directory: URL) -> HostServiceController {
        HostServiceController(
            identity: DeviceIdentity(), settings: NetworkSettings(directAccessPort: "0"),
            defaults: defaults, leaseDirectory: directory,
            makeRuntime: {
                FrameSourceHostRuntime(frameSource: SyntheticFrameSource(width: 640, height: 360),
                                       edition: .full, capabilities: .fullDefault, onInputEvent: { _ in })
            }
        )
    }

    func testOptionalInputsRequireSeparateOptInEvenWithLegacyCameraPreference() throws {
        let defaults = try makeDefaults("host-inputs")
        defaults.set(true, forKey: "native.host.perm.enable-camera")
        let directory = try makeTempDirectory()
        let host = directHost(defaults, directory: directory)
        for permission in [IncomingPermission.microphone, .camera] {
            XCTAssertFalse(permission.defaultEnabled)
            XCTAssertEqual(host.preferences.permissions[permission.rawValue], false)
        }
        host.setPermission(.camera, enabled: true)
        let restored = directHost(defaults, directory: directory)
        XCTAssertEqual(restored.preferences.permissions[IncomingPermission.camera.rawValue], true)
        XCTAssertEqual(restored.preferences.permissions[IncomingPermission.microphone.rawValue], false)
        restored.setPermission(.camera, enabled: false)
        XCTAssertEqual(restored.preferences.permissions[IncomingPermission.camera.rawValue], false)
    }

    func testDirectInputPermissionChangesPreserveListenerViewerAndOtherSettings() async throws {
        let defaults = try makeDefaults("live-inputs")
        let directory = try makeTempDirectory()
        let host = HostServiceController(
            identity: DeviceIdentity(), settings: NetworkSettings(directAccessPort: "0"),
            defaults: defaults, leaseDirectory: directory,
            makeRuntime: {
                FrameSourceHostRuntime(frameSource: SyntheticFrameSource(width: 640, height: 360),
                                       edition: .full, capabilities: .init(microphone: true, camera: true))
            }
        )
        host.startLifecycle()
        await host.waitForTransition()
        let port = try XCTUnwrap(host.boundPort)
        let viewer = SwiftDeskClient(configuration: .init(
            identity: DeviceIdentity(), clientName: "Live viewer", password: host.temporaryPassword
        ))
        let mic = expectation(description: "Microphone enabled in place")
        let camera = expectation(description: "Camera enabled in place")
        let micOff = expectation(description: "Camera remains available after disabling microphone")
        viewer.setCallbacks(onVideoFrame: { _ in }, onHostInputAvailability: { inputs in
            switch (inputs.microphone, inputs.camera) {
            case (true, false): mic.fulfill()
            case (true, true): camera.fulfill()
            case (false, true): micOff.fulfill()
            default: XCTFail("Unexpected availability")
            }
        })
        _ = try await viewer.connect(host: "127.0.0.1", port: port)
        XCTAssertEqual(viewer.hostInputAvailability, .init())
        host.setPermission(.microphone, enabled: true)
        XCTAssertFalse(host.isTransitioning)
        await fulfillment(of: [mic], timeout: 3)
        host.setPermission(.camera, enabled: true)
        await fulfillment(of: [camera], timeout: 3)
        host.setPermission(.microphone, enabled: false)
        await fulfillment(of: [micOff], timeout: 3)
        XCTAssertEqual(host.boundPort, port)
        XCTAssertTrue(host.hasConnectedViewer)
        XCTAssertTrue(host.isRunning)
        let restored = directHost(defaults, directory: directory)
        XCTAssertEqual(restored.preferences, host.preferences)
        XCTAssertEqual(restored.preferences.permissions[IncomingPermission.camera.rawValue], true)
        XCTAssertEqual(restored.preferences.permissions[IncomingPermission.microphone.rawValue], false)
        _ = try await viewer.ping()
        await viewer.disconnect()
        await host.stopLifecycle()
    }

    func testDirectCanPausePersistAndDrainPendingRestarts() async throws {
        let defaults = try makeDefaults("sharing")
        let directory = try makeTempDirectory()
        let host = directHost(defaults, directory: directory)
        host.startLifecycle()
        await host.waitForTransition()
        XCTAssertTrue(host.isRunning)
        XCTAssertNotNil(host.boundPort)
        let other = directHost(defaults, directory: directory)
        other.startLifecycle()
        await other.waitForTransition()
        XCTAssertFalse(other.isRunning)
        XCTAssertNotNil(other.serviceError)
        await other.stopLifecycle()
        host.updateNetworkSettings(NetworkSettings(directAccessEnabled: false))
        await host.waitForTransition()
        XCTAssertFalse(host.isRunning)
        host.updateNetworkSettings(NetworkSettings(directAccessPort: "0"))
        await host.waitForTransition()
        XCTAssertTrue(host.isRunning)
        XCTAssertEqual(host.preferences.permissions[IncomingPermission.microphone.rawValue], false)
        host.setPermission(.microphone, enabled: true)
        host.setPermission(.audio, enabled: false)
        host.setIncomingEnabled(false)
        await host.stopLifecycle()
        XCTAssertFalse(host.isRunning)
        XCTAssertNil(host.boundPort)
        let restored = directHost(defaults, directory: directory)
        XCTAssertFalse(restored.preferences.incomingEnabled)
        XCTAssertEqual(restored.preferences.permissions[IncomingPermission.audio.rawValue], false)
        XCTAssertEqual(restored.preferences.permissions[IncomingPermission.microphone.rawValue], true)
    }

    func testDirectRotatesPermanentPasswordAndRejectsOldCredentials() async throws {
        let host = directHost(try makeDefaults("password"), directory: try makeTempDirectory())
        host.setPermanentPassword("first-secret")
        host.startLifecycle()
        await host.waitForTransition()
        for password in ["first-secret", "second-secret"] {
            host.setPermanentPassword(password)
            await host.waitForTransition()
            let client = SwiftDeskClient(configuration: SwiftDeskClientConfiguration(
                identity: DeviceIdentity(), clientName: "Viewer", password: password
            ))
            _ = try await client.connect(host: "127.0.0.1", port: try XCTUnwrap(host.boundPort))
            await client.disconnect()
        }
        let oldClient = SwiftDeskClient(configuration: SwiftDeskClientConfiguration(
            identity: DeviceIdentity(), clientName: "Old", password: "first-secret"
        ))
        let port = try XCTUnwrap(host.boundPort)
        do {
            _ = try await oldClient.connect(host: "127.0.0.1", port: port)
            XCTFail("Superseded password was accepted")
            await oldClient.disconnect()
        } catch {
            // The host rejected the superseded password.
        }
        await host.stopLifecycle()
    }

    func testConcurrentRelayEditorsCommitExactlyOnePair() async throws {
        let directory = try makeTempDirectory()
        let suite = makeSuiteName("concurrent-relay")
        let baseline = NetworkSettings()
        let drafts = (0..<8).map { NetworkSettings(relay: "relay-\($0).example.com", relayToken: "token-\($0)") }

        let outcomes = await withTaskGroup(of: (Int, NetworkSettingsSaveOutcome).self) { group in
            for (index, draft) in drafts.enumerated() {
                group.addTask {
                    let store = NetworkSettingsStore(preferences: ClientPreferences(suiteName: suite)!,
                                                     directory: directory, localDefaults: .standard)
                    return (index, store.save(draft, changingFrom: baseline))
                }
            }
            var results: [(Int, NetworkSettingsSaveOutcome)] = []
            for await result in group { results.append(result) }
            return results
        }

        let winners = outcomes.filter { $0.1 == .applied }
        XCTAssertEqual(winners.count, 1)
        XCTAssertEqual(outcomes.filter { $0.1 == .conflict }.count, drafts.count - 1)
        let winner = try XCTUnwrap(winners.first)
        let reader = NetworkSettingsStore(preferences: try XCTUnwrap(ClientPreferences(suiteName: suite)),
                                          directory: directory, localDefaults: try makeDefaults("reader"))
        XCTAssertEqual(reader.read(), drafts[winner.0])
    }

    func testFailedRelayFlushLeavesDirectAndDiscoverySettingsUnchanged() throws {
        final class FailingFlushDefaults: UserDefaults {
            private var calls = 0
            override func synchronize() -> Bool {
                calls += 1
                return calls == 1 // Allow the initial refresh, then fail the write.
            }
        }

        let shared = try XCTUnwrap(FailingFlushDefaults(suiteName: makeSuiteName("flush")))
        let local = try makeDefaults("direct")
        let store = NetworkSettingsStore(preferences: ClientPreferences(local: shared),
                                         directory: try makeTempDirectory(), localDefaults: local)
        var draft = store.read()
        draft.relay = "relay.example.com"
        draft.directAccessEnabled = false
        draft.directAccessPort = "12345"
        draft.lanDiscoveryEnabled = true
        XCTAssertEqual(store.save(draft, changingFrom: NetworkSettings()), .unavailable)
        let after = store.read()
        XCTAssertTrue(after.directAccessEnabled)
        XCTAssertEqual(after.directAccessPort, "")
        XCTAssertFalse(after.lanDiscoveryEnabled)
    }

    func testRelayLockFailureDoesNotPartiallySaveForm() throws {
        let defaults = try makeDefaults("unavailable-relay")
        let missing = try makeTempDirectory().appendingPathComponent("missing")
        let store = NetworkSettingsStore(preferences: ClientPreferences(local: defaults),
                                         directory: missing, localDefaults: defaults)
        let draft = NetworkSettings(relay: "relay.example.com", relayToken: "token", directAccessEnabled: false)
        XCTAssertEqual(store.save(draft, changingFrom: NetworkSettings()), .unavailable)
        XCTAssertEqual(store.read(), NetworkSettings())
    }
}
