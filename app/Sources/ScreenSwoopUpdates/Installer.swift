// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import Darwin
import Foundation
import Security

struct Installer {
    static let identifier = "xyz.pan1c.remote"
    static let cameraIdentifier = identifier + ".camera.extension"
    static let bundleName = "ScreenSwoop.app"
    let app: URL
    let team: String

    static func current() throws -> Installer {
        let app = Bundle.main.bundleURL
        var code: SecCode?
        var info: CFDictionary?
        var signature: SecStaticCode?
        guard Bundle.main.bundleIdentifier == identifier, app.pathExtension == "app",
              FileManager.default.isWritableFile(atPath: app.deletingLastPathComponent().path),
              SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &signature) == errSecSuccess, let signature,
              SecCodeCopySigningInformation(signature, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
              team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil
        else { throw UpdateFailure.manualInstall }
        let installer = Installer(app: app, team: team)
        try installer.validateSignature(app, identifier: identifier, failure: .manualInstall)
        return installer
    }

    // The checksum only detects corruption. Authenticate the signed image before mounting
    // and the actual staged app before swapping, independently of the GitHub account.
    private func validateSignature(_ url: URL, identifier: String, failure: UpdateFailure = .verification) throws {
        let requirement = """
        =identifier "\(identifier)" and anchor apple generic and
        certificate 1[field.1.2.840.113635.100.6.2.6] exists and
        certificate leaf[field.1.2.840.113635.100.6.1.13] exists and
        certificate leaf[subject.OU] = "\(team)"
        """
        try run("/usr/bin/codesign", ["--verify", "--strict", "--deep", "--all-architectures",
                                     "-R", requirement, url.path], failure: failure)
    }

    func prepare(download: URL, release: Release) throws -> StagedUpdate {
        let files = FileManager.default
        let work = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: work) }
        let image = work.appending(path: "Update.dmg")
        try files.moveItem(at: download, to: image)
        try release.verify(image)
        let staged = try stage(image: image)
        try validateCandidate(staged.candidate, release: release)
        return staged
    }

    // The release job runs this same verification and staging path on the final DMG.
    func stage(image: URL) throws -> StagedUpdate {
        let files = FileManager.default
        try validateSignature(image, identifier: Self.identifier + ".dmg")
        try run("/usr/sbin/spctl", ["--assess", "--type", "open", "--context", "context:primary-signature", image.path])
        try Task.checkCancellation()

        let mount = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: mount, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { _ = rmdir(mount.path) }
        try run("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-mountpoint", mount.path, image.path])
        defer {
            do { try run("/usr/bin/hdiutil", ["detach", mount.path]) }
            catch { try? run("/usr/bin/hdiutil", ["detach", "-force", mount.path]) }
        }
        let source = mount.appending(path: Self.bundleName, directoryHint: .isDirectory)
        guard try source.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
            throw UpdateFailure.verification
        }
        let staged = try StagedUpdate(app: app)
        try files.copyItem(at: source, to: staged.candidate)
        return staged
    }

    func validateCandidate(_ candidate: URL, release: Release) throws {
        try validateSignature(candidate, identifier: Self.identifier)
        // The system extension is installed separately by macOS. Verify its
        // own identity and team before replacing a working Direct bundle.
        try validateSignature(Self.embeddedCamera(in: candidate), identifier: Self.cameraIdentifier)
        guard let info = try? Self.metadata(candidate),
              info["CFBundleIdentifier"] == Self.identifier, info["CFBundleExecutable"] == "ScreenSwoop",
              info["CFBundleShortVersionString"] == release.version,
              info["LSMinimumSystemVersion"] == release.minimumOS else { throw UpdateFailure.verification }
    }

    static func embeddedCamera(in app: URL) throws -> URL {
        let relative = "Contents/Library/SystemExtensions/\(cameraIdentifier).systemextension"
        let camera = app.resolvingSymlinksInPath().appending(path: relative, directoryHint: .isDirectory)
        guard camera.resolvingSymlinksInPath().path == camera.path,
              let info = try? metadata(camera),
              info["CFBundlePackageType"] == "SYSX",
              info["CFBundleIdentifier"] == cameraIdentifier,
              info["CFBundleExecutable"] == cameraIdentifier,
              info["CFBundleVersion"]?.isEmpty == false else { throw UpdateFailure.verification }
        return camera
    }

    static func metadata(_ app: URL) throws -> [String: String] {
        // Bundle caches metadata by URL, which can hide a concurrent install.
        let data = try Data(contentsOf: app.appending(path: "Contents/Info.plist"))
        let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        return (plist as? [String: Any])?.compactMapValues { $0 as? String } ?? [:]
    }

    private func run(_ tool: String, _ arguments: [String], failure: UpdateFailure = .verification) throws {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: tool)
        task.arguments = arguments
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        try task.run()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw failure }
    }
}

final class StagedUpdate {
    private let directory: URL
    let candidate: URL
    private let app: URL
    private var needsCleanup = true

    init(app: URL) throws {
        self.app = app
        directory = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                appropriateFor: app, create: true)
        candidate = directory.appending(path: Installer.bundleName, directoryHint: .isDirectory)
    }

    deinit {
        if needsCleanup { try? FileManager.default.removeItem(at: directory) }
    }

    /// Both directories must be on the same filesystem. Never delete the live app
    /// as a fallback when macOS denies the swap or the volume lacks RENAME_SWAP.
    @MainActor
    func install(current: String, relaunch: (URL) async -> Bool) async throws {
        // The app inode changes during the swap. Lock its stable parent through
        // the version check, Launch Services response and any rollback.
        let lock = open(app.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard lock >= 0 else { throw UpdateFailure.installation }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw UpdateFailure.installation }
        let info = try Installer.metadata(app)
        guard info["CFBundleIdentifier"] == Installer.identifier, info["CFBundleShortVersionString"] == current,
              renamex_np(candidate.path, app.path, UInt32(RENAME_SWAP)) == 0 else {
            throw UpdateFailure.installation
        }
        guard await relaunch(app) else {
            needsCleanup = renamex_np(candidate.path, app.path, UInt32(RENAME_SWAP)) == 0
            throw UpdateFailure.installation
        }
        // AppKit can exit before the last reference is released.
        needsCleanup = false
        try? FileManager.default.removeItem(at: directory)
    }
}
