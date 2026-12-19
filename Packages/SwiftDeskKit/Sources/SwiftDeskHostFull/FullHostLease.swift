// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

#if os(macOS)
import Darwin
import Foundation

/// Holds the per-user lock while a full host is active, including during desktop restoration.
/// Keep the lock file in place so every process attempts to lock the same inode.
public final class FullHostLease {
    private let descriptor: Int32

    public init(directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ScreenSwoop", isDirectory: true)) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("full-host.lock").path
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | O_EXLOCK, 0o600)
        guard fd >= 0 else {
            if errno == EWOULDBLOCK { throw LeaseError.busy }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        descriptor = fd
    }

    private enum LeaseError: LocalizedError {
        case busy
        var errorDescription: String? { "Another ScreenSwoop host is using this Mac. Stop sharing there first." }
    }

    deinit { close(descriptor) }
}
#endif
