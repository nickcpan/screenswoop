// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import Foundation
import SwiftDeskCore

protocol InputSource<Frame>: AnyObject, Sendable {
    associatedtype Frame: Sendable
    func authorize() async throws
    func start(onFrame: @escaping @Sendable (Frame) -> Void,
               onFailure: @escaping @Sendable (Error) -> Void) async throws
    func stop()
}

protocol SelectableInputSource: AnyObject, Sendable {
    func selectDevice(id: String?) async throws
}

protocol InputEncoder {
    associatedtype Frame: Sendable
    static var kind: StreamKind { get }
    static var capacity: Int { get }
    static var timeout: Error { get }
    static func request(_ id: UInt64) -> ControlMessage
    static func stop(_ id: UInt64) -> ControlMessage
    static func failure(_ status: InputSharingStatus) -> Error
    init() throws
    func encode(_ frame: Frame, generation: UInt64) throws -> Data?
}

/// One explicit sharing request. A host can request media only within this
/// grant, and each reader interval owns its own hardware, encoder and queue.
final class InputUplink<Encoder: InputEncoder>: @unchecked Sendable {
    typealias Source = any InputSource<Encoder.Frame>

    private struct Capture {
        let id: UInt64
        let source: Source
        let frames: AsyncStream<Encoder.Frame>.Continuation
        let startup: Task<Void, Never>
        let sender: Task<Void, Never>
        var running = false

        func stop() {
            frames.finish()
            sender.cancel()
            startup.cancel()
            source.stop()
        }
    }

    let generation: UInt64
    private let tunnel: any SessionTunnel
    private let makeSource: @Sendable () -> Source
    private let makeSelectableSource: (@Sendable (String?) -> Source)?
    private var selectedDeviceID: String?
    private var switchingDevice = false
    private let onActivityChanged: @Sendable (Bool) -> Void
    private let activityQueue = DispatchQueue(label: "xyz.pan1c.remote.input.activity")
    private let onFailure: @Sendable (Error) -> Void
    private let response = AsyncThrowingStream.makeStream(of: Void.self, bufferingPolicy: .bufferingOldest(1))
    private let lock = NSLock()
    private var requested = false
    private var started = false
    private var failed = false
    private var stopped = false
    private var lastMediaGeneration: UInt64 = 0
    private var capture: Capture?

    var isCapturing: Bool { lock.withLock { capture?.running == true } }

    init(generation: UInt64, tunnel: any SessionTunnel, makeSource: @escaping @Sendable () -> Source,
         makeSelectableSource: (@Sendable (String?) -> Source)? = nil, selectedDeviceID: String? = nil,
         onActivityChanged: @escaping @Sendable (Bool) -> Void,
         onFailure: @escaping @Sendable (Error) -> Void) {
        self.generation = generation
        self.tunnel = tunnel
        self.makeSource = makeSource
        self.makeSelectableSource = makeSelectableSource
        self.selectedDeviceID = selectedDeviceID
        self.onActivityChanged = onActivityChanged
        self.onFailure = onFailure
    }

    func start() async throws {
        try await withTaskCancellationHandler {
            // Prompt on the user's action. Waiting for OS permission must never
            // reserve a host device or start a local capture session.
            try Task.checkCancellation()
            let source = lock.withLock { sourceLocked() }
            try await source.authorize()
            try lock.withLock {
                try Task.checkCancellation()
                guard !stopped, !failed else { throw CancellationError() }
                requested = true
            }
            let timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(8)) } catch { return }
                self?.fail(Encoder.timeout, duringStartup: true)
            }
            let request = Task { [weak self, tunnel, generation] in
                do {
                    try Task.checkCancellation()
                    try await tunnel.send(kind: .control, payload: WireCodec.encodeControl(Encoder.request(generation)))
                } catch {
                    if !Task.isCancelled { self?.fail(Encoder.failure(.unavailable)) }
                }
            }
            defer {
                timeout.cancel()
                request.cancel()
            }
            var iterator = response.stream.makeAsyncIterator()
            guard try await iterator.next() != nil else { throw CancellationError() }
            try Task.checkCancellation()
        } onCancel: {
            self.stop()
        }
    }

    /// Called in control-channel order. Teardown runs outside the lock because
    /// cancelling a startup can synchronously join the capture queue.
    func receive(_ status: InputSharingStatus) {
        switch status {
        case .standby:
            let previous = lock.withLock { () -> Capture? in
                guard requested, !stopped, !failed else { return nil }
                defer { capture = nil }
                return capture
            }
            previous?.stop()
            if previous?.running == true { reportActivity(false) }
            lock.withLock { if requested, !stopped, !failed { acceptLocked() } }
        case .ready(let id):
            lock.withLock {
                guard requested, !stopped, !failed, capture == nil, id > lastMediaGeneration else { return }
                lastMediaGeneration = id
                beginCaptureLocked(id)
            }
        case .unavailable, .busy, .locked:
            if lock.withLock({ requested }) { fail(Encoder.failure(status)) }
        }
    }

    func selectDevice(id: String?) async throws {
        let (source, previous, mediaID) = try lock.withLock {
            guard makeSelectableSource != nil, !stopped, !failed, !switchingDevice else {
                throw Encoder.failure(.unavailable)
            }
            let previous = selectedDeviceID
            selectedDeviceID = id
            let source = capture?.source as? any SelectableInputSource
            switchingDevice = source != nil
            return (source, previous, capture?.id)
        }
        guard let source else { return }
        defer { lock.withLock { switchingDevice = false } }
        do {
            try await source.selectDevice(id: id)
        } catch {
            let reportError = lock.withLock {
                if stopped || failed { return true }
                // If demand changed, the old source cannot apply the preference.
                // The new capture will pick up the selection from the factory.
                guard capture?.id == mediaID else { return false }
                selectedDeviceID = previous
                return true
            }
            if reportError { throw error }
        }
    }

    private func sourceLocked() -> Source {
        makeSelectableSource?(selectedDeviceID) ?? makeSource()
    }

    private func beginCaptureLocked(_ id: UInt64) {
        let source = sourceLocked()
        let (stream, frames) = AsyncStream.makeStream(
            of: Encoder.Frame.self, bufferingPolicy: .bufferingNewest(Encoder.capacity)
        )
        let sender = Task { [weak self, tunnel] in
            do {
                let encoder = try Encoder()
                for await frame in stream {
                    try Task.checkCancellation()
                    guard let payload = try encoder.encode(frame, generation: id) else { continue }
                    try Task.checkCancellation()
                    try await tunnel.send(kind: Encoder.kind, payload: payload)
                }
            } catch {
                self?.fail(error, captureID: id)
            }
        }
        let startup = Task { [weak self] in
            do {
                try Task.checkCancellation()
                try await source.start(onFrame: { frames.yield($0) }, onFailure: { [weak self] error in
                    self?.fail(error, captureID: id)
                })
                try Task.checkCancellation()
                self?.didStartCapture(id)
            } catch {
                self?.fail(error, captureID: id)
            }
        }
        capture = Capture(id: id, source: source, frames: frames, startup: startup, sender: sender)
    }

    private func didStartCapture(_ id: UInt64) {
        lock.withLock {
            guard !stopped, !failed, capture?.id == id else { return }
            capture?.running = true
            // Queue before releasing the lock, so a racing stop can't publish
            // "off" first. Client callbacks may themselves stop this uplink.
            reportActivity(true)
            acceptLocked()
        }
    }

    private func reportActivity(_ active: Bool) {
        activityQueue.async { [onActivityChanged] in onActivityChanged(active) }
    }

    private func acceptLocked() {
        guard !started else { return }
        started = true
        response.continuation.yield(())
        response.continuation.finish()
    }

    func revokeAvailability() {
        fail(Encoder.failure(.unavailable))
    }

    private func fail(_ error: Error, captureID: UInt64? = nil, duringStartup: Bool = false) {
        let notify = lock.withLock {
            guard !stopped, !failed, !duringStartup || !started,
                  captureID == nil || capture?.id == captureID else { return false }
            failed = true
            if !started { response.continuation.finish(throwing: error) }
            return started
        }
        if notify { onFailure(error) }
    }

    func stop() {
        let cleanup = lock.withLock { () -> (Capture?, Bool)? in
            guard !stopped else { return nil }
            stopped = true
            defer { capture = nil }
            return (capture, requested)
        }
        guard let (previous, requested) = cleanup else { return }
        response.continuation.finish()
        previous?.stop()
        if previous?.running == true { reportActivity(false) }
        guard requested else { return }
        Task { [generation, tunnel] in
            try? await tunnel.send(kind: .control, payload: WireCodec.encodeControl(Encoder.stop(generation)))
        }
    }

    deinit { stop() }
}
