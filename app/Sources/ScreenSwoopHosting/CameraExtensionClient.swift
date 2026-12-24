// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import Foundation
import SystemExtensions

enum CameraExtensionCommand: Sendable {
    case status, activate, automaticUpdate, deactivate

    var isActivation: Bool { self == .activate || self == .automaticUpdate }

    // Recheck at the point macOS asks to replace the existing extension.
    // The user or another copy of Direct can change it after our status query.
    func permitsReplacement(existing: String, enabled: Bool, incoming: String) -> Bool {
        guard let old = InputComponentBuild(existing), let new = InputComponentBuild(incoming) else { return false }
        switch self {
        case .automaticUpdate: return enabled && old < new
        case .activate: return old <= new
        case .status, .deactivate: return false
        }
    }
}

enum CameraExtensionEvent: Equatable, Sendable {
    case inactive, disabled, approvalRequired, approvalPending, enabled, updateAvailable, needsRestart, failed(String)
}

/// Only Direct links SystemExtensions. The OS checks the profile, signature and
/// containing app at activation time. Reading bundle metadata never activates it.
@MainActor
struct CameraExtensionClient {
    enum Installation: Equatable { case absent, incompatible, installed(String) }

    let identifier: String
    let location: URL

    init(application: URL = Bundle.main.bundleURL, directID: String = Bundle.main.bundleIdentifier ?? "") {
        identifier = directID + ".camera.extension"
        location = application.appending(path: "Contents/Library/SystemExtensions/\(identifier).systemextension")
    }

    var installation: Installation {
        guard FileManager.default.fileExists(atPath: location.path) else { return .absent }
        guard let data = try? Data(contentsOf: location.appending(path: "Contents/Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundlePackageType"] as? String == "SYSX",
              info["CFBundleIdentifier"] as? String == identifier,
              info["CFBundleExecutable"] as? String == identifier,
              let version = info["CFBundleVersion"] as? String,
              InputComponentBuild(version) != nil else { return .incompatible }
        return .installed(version)
    }

    func events(for command: CameraExtensionCommand) -> AsyncStream<CameraExtensionEvent> {
        let channel = AsyncStream<CameraExtensionEvent>.makeStream()
        guard case .installed(let version) = installation else {
            channel.continuation.finish()
            return channel.stream
        }
        let delegate = CameraExtensionRequest(command: command, identifier: identifier, version: version,
                                              result: channel.continuation)
        // OSSystemExtensionRequest only holds a weak delegate. Detach on cancellation
        // so a subsequent macOS approval can never complete a cancelled permission.
        channel.continuation.onTermination = { _ in
            Task { @MainActor in delegate.detach() }
        }
        delegate.submit()
        return channel.stream
    }
}

@MainActor
private final class CameraExtensionRequest: NSObject, @preconcurrency OSSystemExtensionRequestDelegate {
    private let identifier: String
    private let version: String
    private let command: CameraExtensionCommand
    private let result: AsyncStream<CameraExtensionEvent>.Continuation
    private var request: OSSystemExtensionRequest?
    private var sentApproval = false

    init(command: CameraExtensionCommand, identifier: String, version: String,
         result: AsyncStream<CameraExtensionEvent>.Continuation) {
        self.command = command
        self.identifier = identifier
        self.version = version
        self.result = result
    }

    func detach() {
        request?.delegate = nil
        request = nil
    }

    func submit() {
        let request: OSSystemExtensionRequest
        switch command {
        case .status:
            request = .propertiesRequest(forExtensionWithIdentifier: identifier, queue: .main)
        case .activate, .automaticUpdate:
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
        if installed.contains(where: \.isAwaitingUserApproval) { return finish(.approvalRequired) }
        let active = installed.filter(\.isEnabled)
        guard !active.isEmpty else {
            if #available(macOS 15, *), !installed.isEmpty { return finish(.disabled) }
            return finish(.inactive)
        }
        let builds = active.compactMap { InputComponentBuild($0.bundleVersion) }
        guard builds.count == active.count, let latest = builds.max(), let embedded = InputComponentBuild(version)
        else { return finish(.failed("")) }
        finish(latest < embedded ? .updateAvailable : .enabled)
    }

    func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties,
                 withExtension incoming: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        let enabled = existing.isEnabled && !existing.isUninstalling && !existing.isAwaitingUserApproval
        guard self.request === request, incoming.bundleVersion == version,
              command.permitsReplacement(existing: existing.bundleVersion, enabled: enabled, incoming: version)
        else { return .cancel }
        return .replace
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        guard self.request === request, command.isActivation, !sentApproval else { return }
        sentApproval = true
        result.yield(.approvalPending)
    }

    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        guard self.request === request else { return }
        switch result {
        case .willCompleteAfterReboot: finish(.needsRestart)
        case .completed:
            switch command {
            case .status: finish(.failed(""))
            case .activate, .automaticUpdate: finish(.enabled)
            case .deactivate: finish(.inactive)
            }
        @unknown default: finish(.failed(""))
        }
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        guard self.request === request else { return }
        let failure = error as NSError
        if failure.domain == OSSystemExtensionErrorDomain,
           failure.code == OSSystemExtensionError.Code.unsupportedParentBundleLocation.rawValue {
            finish(.failed("Move ScreenSwoop to Applications and reopen it to enable the camera."))
        } else {
            finish(.failed("\(failure.localizedDescription) (\(failure.domain) \(failure.code))"))
        }
    }

    private func finish(_ event: CameraExtensionEvent) {
        detach()
        result.yield(event)
        result.finish()
    }
}
