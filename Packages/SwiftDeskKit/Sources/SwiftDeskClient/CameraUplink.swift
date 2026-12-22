// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import Foundation
import SwiftDeskCore

protocol CameraSource: AnyObject, Sendable {
    func authorize() async throws
    func start(onFrame: @escaping @Sendable (Data) -> Void,
               onFailure: @escaping @Sendable (Error) -> Void) async throws
    func stop()
}

extension CameraCapture: CameraSource {}

/// A single, explicitly requested camera grant, bound to one tunnel. A host can
/// decline or revoke the request, but it cannot initiate a recording.
final class CameraUplink: @unchecked Sendable {
    let generation: UInt64
    private let tunnel: any SessionTunnel
    private let source: any CameraSource
    private let lock = NSLock()
    private var stopped = false
    private var requested = false
    private var startup: Task<Void, Error>?
    private var sender: Task<Void, Never>?
    private var decision: CameraStatus?
    private let response = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingOldest(1))
    private let frames = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingNewest(1))
    private let onFailure: @Sendable (Error) -> Void

    init(generation: UInt64, tunnel: any SessionTunnel, source: any CameraSource,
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
        // A system permission prompt may remain open indefinitely. It must
        // resolve before reserving the host's exclusive virtual camera.
        try Task.checkCancellation()
        try await source.authorize()
        try lock.withLock {
            try Task.checkCancellation()
            guard !stopped else { throw CancellationError() }
            requested = true
        }
        let timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            self?.response.continuation.finish()
        }
        let request = Task { [weak self, tunnel, generation] in
            do {
                try Task.checkCancellation()
                let payload = try WireCodec.encodeControl(.cameraStart(generation: generation))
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
            case .busy: throw CameraCaptureError.busy
            case .locked: throw CameraCaptureError.locked
            case .unavailable: throw CameraCaptureError.unavailable
            case nil: throw CameraCaptureError.timedOut
            }
            sender = Task { [frames, tunnel, generation, onFailure] in
                do {
                    for await jpeg in frames.stream {
                        try Task.checkCancellation()
                        try await tunnel.send(kind: .camera, payload: WireCodec.encodeCamera(jpeg, generation: generation))
                    }
                } catch {
                    if !Task.isCancelled { onFailure(error) }
                }
            }
        }
        // Hardware starts only after the host has granted this user request.
        try await source.start(onFrame: { [weak self] jpeg in
            self?.frames.continuation.yield(jpeg)
        }, onFailure: { [weak self] error in self?.onFailure(error) })
        try Task.checkCancellation()
    }

    func receive(_ status: CameraStatus) {
        let result = lock.withLock { () -> Bool? in
            guard requested, !stopped else { return nil }
            // A revocation racing startup always wins, including between the
            // ready response and installation of the sender.
            if decision == nil || status != .ready { decision = status }
            return sender != nil && status != .ready
        }
        guard let revoke = result else { return }
        if revoke {
            onFailure(status == .locked ? CameraCaptureError.locked : .unavailable)
        } else {
            response.continuation.yield(())
        }
    }

    func revokeAvailability() {
        onFailure(CameraCaptureError.unavailable)
    }

    func stop() {
        let cleanup = lock.withLock { () -> (startup: Task<Void, Error>?, sender: Task<Void, Never>?, requested: Bool)? in
            guard !stopped else { return nil }
            stopped = true
            defer { startup = nil; sender = nil }
            return (startup, sender, requested)
        }
        guard let cleanup else { return }
        // Cancellation handlers may synchronously join the capture queue.
        cleanup.startup?.cancel()
        cleanup.sender?.cancel()
        frames.continuation.finish()
        response.continuation.finish()
        source.stop()
        guard cleanup.requested else { return }
        Task { [generation, tunnel] in
            try? await tunnel.send(kind: .control, payload: WireCodec.encodeControl(.cameraStop(generation: generation)))
        }
    }

    deinit { stop() }
}
