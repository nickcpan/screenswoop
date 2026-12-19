// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import CryptoKit
import Foundation

enum UpdateFailure: Error, Equatable {
    case check, unpublished, requiresOS(String), download, verification, manualInstall, installation
}

struct Version: Comparable {
    private let components: [Int]

    init?(_ string: String, lengths: ClosedRange<Int> = 3...3) {
        let parts = string.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { Int($0) }
        guard parts.count <= 3, lengths.contains(parts.count), numbers.count == parts.count,
              numbers.allSatisfy({ $0 >= 0 }), numbers.map(String.init).joined(separator: ".") == string
        else { return nil }
        components = numbers + Array(repeating: 0, count: 3 - parts.count)
    }

    static func < (lhs: Version, rhs: Version) -> Bool {
        lhs.components.lexicographicallyPrecedes(rhs.components)
    }
}

struct Release: Codable, Equatable {
    static let validSizes: ClosedRange<Int64> = 1...(512 * 1024 * 1024)
    static let releases = URL(string: "https://github.com/nickcpan/screenswoop/releases")!
    static let feed = releases.appending(path: "latest/download/ScreenSwoop-update.json")
    let version: String
    let minimumOS: String
    let size: Int64
    let sha256: String

    // Never accept download URLs, commands, or markup from the feed.
    var imageURL: URL { Self.releases.appending(path: "download/v\(version)/ScreenSwoop-\(version).dmg") }
    var notesURL: URL { Self.releases.appending(path: "tag/v\(version)") }

    static func available(in data: Data, current: String,
                          system: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) throws -> Release? {
        guard let release = try? JSONDecoder().decode(Release.self, from: data),
              let latest = Version(release.version), let installed = Version(current),
              let minimum = Version(release.minimumOS, lengths: 2...3),
              let os = Version("\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)"),
              validSizes.contains(release.size),
              release.sha256.utf8.count == 64,
              release.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw UpdateFailure.check }
        guard latest > installed else { return nil }
        guard os >= minimum else { throw UpdateFailure.requiresOS(release.minimumOS) }
        return release
    }

    static func checksum(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func verify(_ image: URL) throws {
        let data = try Data(contentsOf: image, options: .mappedIfSafe)
        guard data.count == size, Self.checksum(data) == sha256
        else { throw UpdateFailure.verification }
    }
}

struct GitHubReleases {
    private let session: URLSession

    init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 600
        session = URLSession(configuration: configuration)
    }

    func check(current: String) async throws -> Release? {
        let limit: Int64 = 8 * 1024
        let request = URLRequest(url: Release.feed, timeoutInterval: 20)
        let (bytes, response) = try await session.bytes(for: request, delegate: Transfer(limit: limit))
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200: break
        case 404: throw UpdateFailure.unpublished
        default: throw UpdateFailure.check
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw UpdateFailure.check }
            data.append(byte)
        }
        return try Release.available(in: data, current: current)
    }

    func download(_ release: Release, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let transfer = Transfer(limit: release.size, progress: progress)
        let (file, response) = try await session.download(for: URLRequest(url: release.imageURL), delegate: transfer)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            try? FileManager.default.removeItem(at: file)
            throw UpdateFailure.download
        }
        return file
    }
}

private final class Transfer: NSObject, URLSessionDownloadDelegate {
    let limit: Int64
    let progress: @Sendable (Double) -> Void

    init(limit: Int64, progress: @escaping @Sendable (Double) -> Void = { _ in }) {
        self.limit = limit
        self.progress = progress
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        let hosts = ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"]
        guard let url = request.url, url.scheme == "https", hosts.contains(url.host ?? ""),
              url.port == nil, url.user == nil, url.password == nil else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesWritten <= limit, totalBytesExpectedToWrite <= limit else {
            downloadTask.cancel()
            return
        }
        progress(Double(totalBytesWritten) / Double(limit))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}
