// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import CoreVideo
import Foundation
import SwiftDeskCore

public protocol HostCameraSink: AnyObject, Sendable {
    /// Delivers one 640 × 480 BGRA frame with IOSurface backing.
    func write(_ buffer: CVPixelBuffer) throws
    /// Flushes queued frames and releases exclusive access.
    func close()
}

public enum CameraRedirectionError: Error, Sendable {
    case unavailable
    case busy
}

/// Scoped to one authenticated session. A newer request can replace its own
/// grant. Stops, device failures and screen locks retire that generation.
final class CameraReceiver: @unchecked Sendable {
    private struct Grant {
        let sink: any HostCameraSink
        let frames: AsyncStream<Data>.Continuation
        let worker: Task<Void, Never>
        var initialMediaWatchdog: Task<Void, Never>?
    }

    private let lock = NSLock()
    private let initialMediaTimeout: Duration
    private var generation: UInt64 = 0
    private var grant: Grant?
    private var closed = false
    private var lastFrame: UInt64 = 0

    init(initialMediaTimeout: Duration = .seconds(10)) {
        self.initialMediaTimeout = initialMediaTimeout
    }

    func start(_ id: UInt64, runtime: any HostRuntime,
               onRevocation: @escaping @Sendable (CameraStatus) async -> Void) -> CameraStatus {
        lock.withLock {
            guard !closed, id > generation else { return .unavailable }
            releaseLocked()
            generation = id
            guard !runtime.isScreenLocked() else { return .locked }
            do {
                let sink = try runtime.openCamera()
                let (stream, frames) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingNewest(1))
                let worker = Task { [weak self] in
                    let codec = CameraFrameCodec()
                    for await jpeg in stream {
                        guard !Task.isCancelled, let self else { break }
                        do {
                            let buffer = try codec.decode(jpeg)
                            let locked = try self.lock.withLock {
                                guard self.generation == id, let grant = self.grant else { return false }
                                if runtime.isScreenLocked() { return true }
                                try grant.sink.write(buffer)
                                self.markMediaDeliveredLocked()
                                return false
                            }
                            if locked {
                                if self.stop(id) { await onRevocation(.locked) }
                                break
                            }
                        } catch {
                            if self.stop(id) { await onRevocation(.unavailable) }
                            break
                        }
                    }
                }
                let initialMediaWatchdog = Task { [weak self, initialMediaTimeout] in
                    do { try await Task.sleep(for: initialMediaTimeout) } catch { return }
                    if self?.expireInitialGrant(id) == true { await onRevocation(.unavailable) }
                }
                lastFrame = 0
                grant = Grant(sink: sink, frames: frames, worker: worker, initialMediaWatchdog: initialMediaWatchdog)
                return .ready
            } catch CameraRedirectionError.busy {
                return .busy
            } catch {
                return .unavailable
            }
        }
    }

    func enqueue(_ data: Data) {
        guard let (id, jpeg) = try? WireCodec.decodeCamera(data) else { return }
        lock.withLock {
            guard generation == id, let grant else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            // Keep the decoder bounded even when an authenticated sender ignores
            // the capture rate. Allow a small amount of arrival-time jitter.
            guard now - lastFrame >= 1_000_000_000 / 18 else { return }
            lastFrame = now
            grant.frames.yield(jpeg)
        }
    }

    @discardableResult
    func stop(_ id: UInt64) -> Bool {
        lock.withLock {
            guard id >= generation else { return false }
            generation = id
            return releaseLocked()
        }
    }

    func suspend() -> UInt64? {
        lock.withLock { releaseLocked() ? generation : nil }
    }

    func close() {
        lock.withLock {
            closed = true
            releaseLocked()
        }
    }

    private func markMediaDeliveredLocked() {
        guard let watchdog = grant?.initialMediaWatchdog else { return }
        grant?.initialMediaWatchdog = nil
        watchdog.cancel()
    }

    private func expireInitialGrant(_ id: UInt64) -> Bool {
        lock.withLock {
            guard generation == id, grant?.initialMediaWatchdog != nil else { return false }
            // Let the watchdog task send the revocation after releasing its grant.
            grant?.initialMediaWatchdog = nil
            return releaseLocked()
        }
    }

    @discardableResult
    private func releaseLocked() -> Bool {
        guard let grant else { return false }
        self.grant = nil
        grant.initialMediaWatchdog?.cancel()
        grant.frames.finish()
        grant.worker.cancel()
        grant.sink.close()
        return true
    }

    deinit { close() }
}
