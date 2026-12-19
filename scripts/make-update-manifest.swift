// Compiled in release.yml with the Direct client's Release and Installer sources.
import Foundation

@main
struct MakeUpdateManifest {
    static func main() throws {
        let arguments = CommandLine.arguments
        guard arguments.count == 3, Version(arguments[1]) != nil else {
            throw UpdateFailure.check
        }
        let version = arguments[1]
        let image = URL(fileURLWithPath: "ScreenSwoop-\(version).dmg")
        let bytes = try Data(contentsOf: image, options: .alwaysMapped)
        guard Release.validSizes.contains(Int64(bytes.count)) else { throw UpdateFailure.verification }

        // Stage only. The release runner never replaces or opens the app.
        let installer = Installer(app: image, team: arguments[2])
        let staged = try installer.stage(image: image)
        let info = try Installer.metadata(staged.candidate)
        guard let minimum = info["LSMinimumSystemVersion"], Version(minimum, lengths: 2...3) != nil else {
            throw UpdateFailure.verification
        }
        let release = Release(version: version, minimumOS: minimum, size: Int64(bytes.count),
                              sha256: Release.checksum(bytes))
        try installer.validateCandidate(staged.candidate, release: release)
        try JSONEncoder().encode(release).write(to: URL(fileURLWithPath: "ScreenSwoop-update.json"))
        try "\(release.sha256)  \(image.lastPathComponent)\n".write(to: image.appendingPathExtension("sha256"),
                                                                 atomically: true, encoding: .utf8)
    }
}
