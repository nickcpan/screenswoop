// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import Foundation
import SwiftDeskCore

protocol MicrophoneSource: AnyObject, Sendable {
    func start(onPCM: @escaping @Sendable ([Float]) -> Void,
               onFailure: @escaping @Sendable (Error) -> Void) async throws
    func stop()
}

extension MicrophoneCapture: MicrophoneSource {}

/// A single, explicitly requested unmute, bound to one tunnel. A host can
/// decline or revoke the request, but it cannot initiate a recording.
final class MicrophoneUplink: @unchecked Sendable {
    let generation: UInt64
    private let tunnel: any SessionTunnel
    private let source: any MicrophoneSource
    private let lock = NSLock()
    private var stopped = false
    private var startup: Task<Void, Error>?
    private var sender: Task<Void, Never>?
    private var decision: MicrophoneStatus?
    private let response = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingOldest(1))
    // A single input tap callback can contain ~100 ms, or ten 512-frame blocks.
    private let frames = AsyncStream.makeStream(of: [Float].self, bufferingPolicy: .bufferingNewest(16))
    private let onFailure: @Sendable (Error) -> Void

    init(generation: UInt64, tunnel: any SessionTunnel, source: any MicrophoneSource,
         onFailure: @escaping @Sendable (Error) -> Void) {
        self.generation = generation
        self.tunnel = tunnel
        self.source = source
        self.onFailure = onFailure
    }

    func start() async throws {
        let task = try lock.withLock { () throws -> Task<Void, Error> in
            guard !stopped else { throw CancellationError() }
            let task = Task { try await self.prepare() }
            startup = task
            return task
        }
        try await withTaskCancellationHandler {
            try await task.value
            try Task.checkCancellation()
        } onCancel: {
            self.stop()
        }
    }

    private func prepare() async throws {
        try Task.checkCancellation()
        let encoder = try AudioToolboxEncoder(bitrateBps: 96_000)
        try await source.start(onPCM: { [weak self] pcm in
            guard let self, self.lock.withLock({ self.sender != nil }) else { return }
            self.frames.continuation.yield(pcm)
        }, onFailure: { [weak self] error in self?.onFailure(error) })
        try Task.checkCancellation()

        // Never transmit pre-grant audio. Discard it even if the user has
        // granted local recording permission and the device is already running.
        let timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            self?.response.continuation.finish()
        }
        let request = Task { [weak self, tunnel, generation] in
            do {
                try Task.checkCancellation()
                let payload = try WireCodec.encodeControl(.microphoneStart(generation: generation))
                try await tunnel.send(kind: .control, payload: payload)
            } catch {
                self?.receive(.unavailable)
            }
        }
        defer {
            timeout.cancel()
            request.cancel()
        }
        var iterator = response.stream.makeAsyncIterator()
        _ = await iterator.next()
        try Task.checkCancellation()
        try lock.withLock {
            guard !stopped else { throw CancellationError() }
            switch decision {
            case .ready: break
            case .busy: throw MicrophoneRedirectionError.busy
            case .locked: throw MicrophoneRedirectionError.locked
            default: throw MicrophoneRedirectionError.unavailable
            }
            sender = Task { [frames, tunnel, generation, onFailure] in
                do {
                    for await pcm in frames.stream {
                        try Task.checkCancellation()
                        let packet = try encoder.encode(pcmFloatInterleaved: pcm,
                                                        presentationTimeMicros: DispatchTime.now().uptimeNanoseconds / 1_000)
                        guard !packet.payload.isEmpty else { continue }
                        try Task.checkCancellation()
                        try await tunnel.send(kind: .audio, payload: WireCodec.encodeMicrophone(packet, generation: generation))
                    }
                } catch {
                    if !Task.isCancelled { onFailure(error) }
                }
            }
        }
    }

    func receive(_ status: MicrophoneStatus) {
        let revoke = lock.withLock {
            guard !stopped else { return false }
            // A revocation racing startup always wins, including between the
            // ready response and installation of the sender.
            if decision == nil || status != .ready { decision = status }
            return sender != nil && status != .ready
        }
        if revoke {
            onFailure(status == .locked ? MicrophoneRedirectionError.locked : .unavailable)
        } else {
            response.continuation.yield(())
        }
    }

    func revokeAvailability() {
        onFailure(MicrophoneRedirectionError.unavailable)
    }

    func stop() {
        let tasks = lock.withLock { () -> (Task<Void, Error>?, Task<Void, Never>?)? in
            guard !stopped else { return nil }
            stopped = true
            defer { startup = nil; sender = nil }
            return (startup, sender)
        }
        guard let tasks else { return }
        // Cancellation handlers may synchronously join the capture queue.
        tasks.0?.cancel()
        tasks.1?.cancel()
        frames.continuation.finish()
        response.continuation.finish()
        source.stop()
        Task { [generation, tunnel] in
            try? await tunnel.send(kind: .control, payload: WireCodec.encodeControl(.microphoneStop(generation: generation)))
        }
    }

    deinit { stop() }
}
