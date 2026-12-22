// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import Foundation
import SwiftDeskCore

public protocol HostMicrophoneSink: AnyObject, Sendable {
    /// One block of 512 mono Float32 samples at 48 kHz.
    func write(_ samples: [Float]) throws
    /// Flush any queued samples and release exclusive access.
    func close()
}

/// One receiver per authenticated session. Neither decoding nor HAL writes run
/// on the tunnel reader. Each grant owns a fresh decoder and bounded queue.
final class MicrophoneReceiver: @unchecked Sendable {
    private struct Grant {
        let sink: any HostMicrophoneSink
        let input: AsyncStream<AudioPacket>.Continuation
        let worker: Task<Void, Never>
        var initialMediaWatchdog: Task<Void, Never>?
    }

    private let lock = NSLock()
    private let initialMediaTimeout: Duration
    private var generation: UInt64 = 0
    private var grant: Grant?
    private var closed = false

    init(initialMediaTimeout: Duration = .seconds(10)) {
        self.initialMediaTimeout = initialMediaTimeout
    }

    func start(_ id: UInt64, runtime: any HostRuntime,
               onFailure: @escaping @Sendable () async -> Void) -> MicrophoneStatus {
        lock.withLock {
            guard !closed, id > generation else { return .unavailable }
            releaseLocked()
            generation = id
            guard !runtime.isScreenLocked() else { return .locked }
            do {
                let decoder = try AudioToolboxDecoder()
                let sink = try runtime.openMicrophone()
                let (stream, input) = AsyncStream.makeStream(
                    of: AudioPacket.self, bufferingPolicy: .bufferingNewest(16)
                )
                let worker = Task { [weak self] in
                    for await packet in stream {
                        guard !Task.isCancelled, let self else { break }
                        do {
                            let pcm = try decoder.decode(packet)
                            guard !pcm.isEmpty else { continue }
                            guard pcm.count == 1024 else { throw AudioCodecError.invalidPCMFrameCount(pcm.count) }
                            let mono = stride(from: 0, to: pcm.count, by: 2).map { i -> Float in
                                let value = (pcm[i] + pcm[i + 1]) * 0.5
                                return value.isFinite ? max(-1, min(1, value)) : 0
                            }
                            try self.lock.withLock {
                                guard self.generation == id, let grant = self.grant else { return }
                                try grant.sink.write(mono)
                                self.markMediaDeliveredLocked()
                            }
                        } catch {
                            if self.stop(id) { await onFailure() }
                            break
                        }
                    }
                }
                let initialMediaWatchdog = Task { [weak self, initialMediaTimeout] in
                    do { try await Task.sleep(for: initialMediaTimeout) } catch { return }
                    if self?.expireInitialGrant(id) == true { await onFailure() }
                }
                grant = Grant(sink: sink, input: input, worker: worker, initialMediaWatchdog: initialMediaWatchdog)
                return .ready
            } catch MicrophoneRedirectionError.busy {
                return .busy
            } catch {
                return .unavailable
            }
        }
    }

    func enqueue(_ data: Data) {
        guard let (id, packet) = try? WireCodec.decodeMicrophone(data) else { return }
        let input = lock.withLock { generation == id ? grant?.input : nil }
        input?.yield(packet)
    }

    /// A stop can arrive before its start when the client cancels a pending request.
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
        grant.input.finish()
        grant.worker.cancel()
        grant.sink.close()
        return true
    }

    deinit { close() }
}
