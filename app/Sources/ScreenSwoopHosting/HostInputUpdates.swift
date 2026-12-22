// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import Foundation
import ScreenSwoopCommon

/// Both devices have independent numeric CFBundleVersion values. Treat
/// e.g. 2 and 2.0 as the same build and never replace an unknown version.
struct InputComponentBuild: Comparable {
    private let components: [UInt]

    init?(_ version: String) {
        let fields = version.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(fields.count) else { return nil }
        var components: [UInt] = []
        for field in fields {
            guard field.utf8.allSatisfy({ (48...57).contains($0) }), let value = UInt(field) else { return nil }
            components.append(value)
        }
        self.components = components + Array(repeating: 0, count: 3 - components.count)
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.components.lexicographicallyPrecedes(rhs.components)
    }
}

/// Check the components themselves after launch. This also covers Finder and
/// enterprise installs, which don't pass through the in-app updater.
@MainActor
final class HostInputUpdates {
    private enum CameraStep {
        case unchecked, checking(String), updating, awaitingApproval, done
    }

    private static let cameraAttempt = "updates.cameraExtensionAttempt"
    private static let microphoneOffer = "updates.microphoneDriverOffer"
    private let defaults: UserDefaults
    private let camera: CameraSetupController
    private let microphoneUpdate: () -> String?
    private var cameraStep: CameraStep
    private var checkMicrophone: Bool

    init(defaults: UserDefaults, preferences: HostPreferences, camera: CameraSetupController,
         microphoneUpdate: @escaping () -> String?) {
        self.defaults = defaults
        self.camera = camera
        self.microphoneUpdate = microphoneUpdate
        cameraStep = preferences.permissions[IncomingPermission.camera.rawValue] == true ? .unchecked : .done
        checkMicrophone = preferences.permissions[IncomingPermission.microphone.rawValue] == true
    }

    func cancel(_ permission: IncomingPermission) {
        switch permission {
        case .camera:
            switch cameraStep {
            case .updating, .awaitingApproval: camera.perform(.cancelActivation)
            default: break
            }
            cameraStep = .done
        case .microphone:
            checkMicrophone = false
        default: break
        }
    }

    /// Called from the foreground window until both checks have completed.
    /// Never enable sharing or install an absent or disabled device here.
    func advance(preferences: HostPreferences, busy: Bool, resuming: Bool = false) -> HostInputUpdateStep {
        if preferences.permissions[IncomingPermission.camera.rawValue] != true { cancel(.camera) }
        if preferences.permissions[IncomingPermission.microphone.rawValue] != true { cancel(.microphone) }
        if case .done = cameraStep, !checkMicrophone { return .finished }
        // A status result from before a session or a focus change may be stale.
        if case .checking = cameraStep, resuming || busy || !preferences.incomingEnabled,
           camera.checkingStatus || camera.state == .updateAvailable {
            cameraStep = .unchecked
        }
        guard !busy, preferences.incomingEnabled else { return .waiting }

        switch cameraStep {
        case .unchecked:
            // Let an earlier query finish before issuing our own. The shared
            // controller coalesces checks while a request is in flight.
            if camera.checkingStatus { return .waiting }
            if let build = camera.embeddedVersion, defaults.string(forKey: Self.cameraAttempt) != build {
                cameraStep = .checking(build)
                camera.perform(.check)
                return .waiting
            }
            cameraStep = .done
        case .checking(let build):
            if camera.state == .checking { return .waiting }
            if camera.state == .updateAvailable, camera.embeddedVersion == build, camera.updateAfterLaunch() {
                // Persist the attempt, not a claim that activation succeeded.
                // Explicit retry remains available if macOS refuses replacement.
                defaults.set(build, forKey: Self.cameraAttempt)
                cameraStep = .updating
                return .waiting
            }
            cameraStep = .done
        case .updating, .awaitingApproval:
            if camera.state == .starting { camera.perform(.poll) }
            switch camera.state {
            case .checking, .starting: return .waiting
            case .needsApproval where camera.awaitingApproval:
                if case .updating = cameraStep {
                    cameraStep = .awaitingApproval
                    return .cameraNeedsAttention(.needsApproval)
                }
                // Approval may be deferred indefinitely. Check the microphone
                // independently and resume when the camera state changes.
            case .deviceMissing, .needsRestart, .needsApproval, .failed:
                cameraStep = .done
                return .cameraNeedsAttention(camera.state)
            default:
                cameraStep = .done
            }
        case .done: break
        }

        guard checkMicrophone else { return .finished }
        checkMicrophone = false
        guard let build = microphoneUpdate(), defaults.string(forKey: Self.microphoneOffer) != build
        else { return .finished }
        defaults.set(build, forKey: Self.microphoneOffer)
        return .offerMicrophone(build)
    }
}
