// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import Darwin
import Foundation
import SystemExtensions

@main
struct CameraManager {
    @MainActor
    static func main() {
        guard CommandLine.arguments.count == 2,
              let command = CameraHelperCommand(rawValue: CommandLine.arguments[1]),
              isPipe(STDIN_FILENO),
              isPipe(STDOUT_FILENO),
              CameraHelperTrust.isDirectParent()
        else { return }

        let parentPipe = DispatchSource.makeReadSource(
            fileDescriptor: STDIN_FILENO,
            queue: DispatchQueue(label: "ScreenSwoopCamera.parentPipe")
        )
        parentPipe.setEventHandler { @Sendable in
            var bytes = [UInt8](repeating: 0, count: 256)
            let count = bytes.withUnsafeMutableBytes {
                Darwin.read(STDIN_FILENO, $0.baseAddress, $0.count)
            }
            if count == 0 || (count < 0 && errno != EINTR) {
                _exit(EXIT_SUCCESS)
            }
        }
        parentPipe.activate()

        let controller = CameraRequest(command: command)
        withExtendedLifetime((parentPipe, controller)) {
            controller.submit()
            RunLoop.main.run()
        }
    }

    private static func isPipe(_ descriptor: Int32) -> Bool {
        var info = stat()
        return fstat(descriptor, &info) == 0 && (info.st_mode & S_IFMT) == S_IFIFO
    }
}

@MainActor
private final class CameraRequest: NSObject, @preconcurrency OSSystemExtensionRequestDelegate {
    private let identifier = "xyz.pan1c.remote.camera.extension"
    private let command: CameraHelperCommand
    private var request: OSSystemExtensionRequest?
    private var sentApproval = false

    init(command: CameraHelperCommand) {
        self.command = command
    }

    func submit() {
        let request: OSSystemExtensionRequest
        switch command {
        case .status:
            request = .propertiesRequest(forExtensionWithIdentifier: identifier, queue: .main)
        case .activate:
            request = .activationRequest(forExtensionWithIdentifier: identifier, queue: .main)
        case .deactivate:
            request = .deactivationRequest(forExtensionWithIdentifier: identifier, queue: .main)
        }
        self.request = request
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    func request(_ request: OSSystemExtensionRequest, foundProperties properties: [OSSystemExtensionProperties]) {
        guard self.request === request, command == .status else { return }
        let installed = properties.filter { !$0.isUninstalling }
        if installed.contains(where: \.isAwaitingUserApproval) {
            report(.approvalRequired)
        }

        let active = installed.filter(\.isEnabled).max {
            $0.bundleVersion.compare($1.bundleVersion, options: .numeric) == .orderedAscending
        }
        guard let active else {
            if #available(macOS 15, *), !installed.isEmpty {
                report(.disabled)
            }
            report(.inactive)
        }

        let embeddedURL = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Library/SystemExtensions/\(identifier).systemextension")
        if let embeddedBuild = Bundle(url: embeddedURL)?.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
           active.bundleVersion.compare(embeddedBuild, options: .numeric) == .orderedAscending {
            report(.updateAvailable)
        }
        report(.enabled)
    }

    func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties,
                 withExtension incoming: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        guard self.request === request, command == .activate,
              existing.bundleVersion.compare(incoming.bundleVersion, options: .numeric) != .orderedDescending
        else { return .cancel }
        return .replace
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        guard self.request === request, command == .activate, !sentApproval else { return }
        sentApproval = true
        send(.approvalPending)
    }

    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        guard self.request === request else { return }
        switch result {
        case .willCompleteAfterReboot:
            report(.needsRestart)
        case .completed:
            switch command {
            case .status:
                report(.failed(String(localized: "macOS did not return camera extension properties.")))
            case .activate:
                report(.enabled)
            case .deactivate:
                report(.inactive)
            }
        @unknown default:
            report(.failed(String(localized: "macOS returned an unknown camera extension result.")))
        }
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        guard self.request === request else { return }
        let failure = error as NSError
        let description: String
        if failure.domain == OSSystemExtensionErrorDomain,
           failure.code == OSSystemExtensionError.Code.codeSignatureInvalid.rawValue {
            description = String(localized: "macOS rejected the camera signature. Install a notarized copy of ScreenSwoop Camera and try again.")
        } else {
            description = failure.localizedDescription
        }
        let detail = "\(description) (\(failure.domain) \(failure.code))"
        report(.failed(String(detail.unicodeScalars.prefix(512))))
    }

    private func send(_ event: CameraHelperEvent) {
        do {
            var line = try JSONEncoder().encode(event)
            line.append(0x0A)
            try FileHandle.standardOutput.write(contentsOf: line)
        } catch {
            _exit(EXIT_FAILURE)
        }
    }

    private func report(_ event: CameraHelperEvent) -> Never {
        send(event)
        _exit(EXIT_SUCCESS)
    }
}
