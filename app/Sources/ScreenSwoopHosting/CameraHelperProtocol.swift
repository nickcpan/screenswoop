// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import Foundation
import Security

/// Also compiled into the optional helper. One process owns exactly one request.
enum CameraHelperCommand: String, Sendable {
    case status, activate, deactivate
}

enum CameraHelperEvent: Codable, Equatable, Sendable {
    case inactive, disabled, approvalRequired, approvalPending, enabled, updateAvailable, needsRestart, failed(String)
}

enum CameraHelperTrust {
    static let identifier = "xyz.pan1c.remote.camera"

    static var signingTeam: String? {
        var own: SecCode?
        var code: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &own) == errSecSuccess, let own,
              SecCodeCopyStaticCode(own, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
              team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil else { return nil }
        return team
    }

    static func requirement(team: String, identifier: String) -> SecRequirement? {
        var requirement: SecRequirement?
        let rule = #"anchor apple generic and identifier "\#(identifier)" and certificate leaf[subject.OU] = "\#(team)""#
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess else { return nil }
        return requirement
    }

    // Only the actual parent can supply the command and inherited pipe endpoints.
    // Recheck parentage after validation so an exited parent cannot be replaced by PID reuse.
    static func isDirectParent() -> Bool {
        let pid = getppid()
        guard pid > 1, let team = signingTeam,
              let requirement = requirement(team: team, identifier: "xyz.pan1c.remote") else { return false }
        var parent: SecCode?
        let attributes = [kSecGuestAttributePid: NSNumber(value: pid),
                          kSecGuestAttributeDynamicCode: NSNumber(value: true)] as CFDictionary
        return SecCodeCopyGuestWithAttributes(nil, attributes, [], &parent) == errSecSuccess
            && parent.map { SecCodeCheckValidity($0, [], requirement) == errSecSuccess } == true
            && getppid() == pid
    }
}
