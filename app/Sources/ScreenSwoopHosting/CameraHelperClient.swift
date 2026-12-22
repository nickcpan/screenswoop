// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import Darwin
import Foundation
import LightweightCodeRequirements
import Security

/// Short-lived direct child, with no public service, shared files or listening port.
struct CameraHelperClient: Sendable {
    enum Installation: Equatable { case absent, incompatible, installed(String) }

    let bundle: URL

    var installation: Installation {
        guard FileManager.default.fileExists(atPath: bundle.path) else { return .absent }
        // Bundle caches its metadata, but Installer can replace this app while Direct is open.
        let plist = bundle.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["ScreenSwoopCameraIPCVersion"] as? Int == 1,
              info["ScreenSwoopCameraReportsReaders"] as? Bool == true,
              info["LSBackgroundOnly"] as? Bool == true,
              info["CFBundleIdentifier"] as? String == CameraHelperTrust.identifier,
              info["CFBundleExecutable"] as? String == "ScreenSwoopCamera",
              let version = info["CFBundleVersion"] as? String else { return .incompatible }
        return .installed(version)
    }

    func events(for command: CameraHelperCommand) -> AsyncStream<CameraHelperEvent> {
        AsyncStream { continuation in
            let process = Process()
            let input = Pipe()
            let output = Pipe()
            process.executableURL = bundle.appendingPathComponent("Contents/MacOS/ScreenSwoopCamera")
            process.arguments = [command.rawValue]
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            continuation.onTermination = { reason in
                // EOF also ends an outstanding approval request if the host quits.
                try? input.fileHandleForWriting.close()
                if case .cancelled = reason, process.isRunning { process.terminate() }
            }
            DispatchQueue.global(qos: .userInitiated).async {
                defer { continuation.finish() }
                do {
                    try validate(process)
                    try process.run()
                    try CameraHelperDecoder.readEvents(from: output.fileHandleForReading) { event in
                        continuation.yield(event)
                    }
                } catch {
                    continuation.yield(.failed(error.localizedDescription))
                }
            }
        }
    }

    private func validate(_ process: Process) throws {
        var code: SecStaticCode?
        guard case .installed = installation,
              let team = CameraHelperTrust.signingTeam,
              let requirement = CameraHelperTrust.requirement(team: team, identifier: CameraHelperTrust.identifier),
              SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess else {
            throw CocoaError(.executableLoad)
        }
        if #available(macOS 14.4, *) {
            // Also bind the check to the executable the kernel actually launches.
            process.launchRequirement = try LaunchCodeRequirement.allOf {
                SigningIdentifier(CameraHelperTrust.identifier)
                TeamIdentifier(team)
                ValidationCategory.in(.developerID, .development)
            }
        }
    }
}

/// Pipe reads can split a single JSON line, or combine the approval and final events.
struct CameraHelperDecoder {
    private var pending = Data()

    static func readEvents(from pipe: FileHandle, receive: (CameraHelperEvent) -> Void) throws {
        var decoder = Self()
        var bytes = [UInt8](repeating: 0, count: 4096)
        while true {
            // A single read returns as soon as approvalPending arrives. A fill-buffer
            // read may block until approval closes the pipe, hiding the prompt.
            let count = bytes.withUnsafeMutableBytes { Darwin.read(pipe.fileDescriptor, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else {
                receive(.failed(""))
                return
            }
            for event in try decoder.append(Data(bytes.prefix(count))) {
                receive(event)
                if event != .approvalPending { return }
            }
        }
    }

    mutating func append(_ data: Data) throws -> [CameraHelperEvent] {
        pending.append(data)
        var events: [CameraHelperEvent] = []
        while let end = pending.firstIndex(of: 10) {
            let line = pending[..<end]
            guard line.count <= 4096 else { throw CocoaError(.fileReadCorruptFile) }
            events.append(try JSONDecoder().decode(CameraHelperEvent.self, from: line))
            pending.removeSubrange(...end)
        }
        guard pending.count <= 4096 else { throw CocoaError(.fileReadCorruptFile) }
        return events
    }
}
