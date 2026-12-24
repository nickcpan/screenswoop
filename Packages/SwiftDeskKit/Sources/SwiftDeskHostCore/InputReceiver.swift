// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import Foundation
import OSLog
import SwiftDeskCore

private let inputLog = Logger(subsystem: "xyz.pan1c.remote", category: "HostInputs")

public protocol HostInputSink<Frame>: AnyObject, Sendable {
    associatedtype Frame
    /// True only while applications are reading this virtual input. A writer doesn't count.
    func hasReaders() throws -> Bool
    func write(_ frame: Frame) throws
    /// Flush any queued media and release exclusive access.
    func close()
}

extension HostInputSink {
    var inputSink: any HostInputSink<Frame> { self }
}

protocol InputDecoder {
    associatedtype Packet: Sendable
    associatedtype Frame
    static var bufferCapacity: Int { get }
    /// While catching up, coalesce decoded output at this interval. Zero keeps every frame.
    static var catchUpInterval: Duration { get }
    static func open(_ runtime: any HostRuntime) throws -> any HostInputSink<Frame>
    static func unpack(_ data: Data) throws -> (UInt64, Packet)
    init() throws
    func decode(_ packet: Packet) throws -> Frame?
}

/// One exclusive grant per device and session. Keep the sink in standby, but
/// allocate a fresh decoder, queue and first-frame watchdog for each use.
final class InputReceiver<Decoder: InputDecoder>: @unchecked Sendable {
    private struct Grant {
        let sink: any HostInputSink<Decoder.Frame>
        let runtime: any HostRuntime
        let revoke: @Sendable (InputSharingStatus) async -> Void
        var acknowledged = false
    }

    private typealias QueuedPacket = (number: Int, packet: Decoder.Packet)

    private struct Stream {
        let id: UInt64
        let input: AsyncStream<QueuedPacket>.Continuation
        let worker: Task<Void, Never>
        var watchdog: Task<Void, Never>?
        var receivedPackets = 0
        var droppedPackets = 0
        var decodedFrames = 0
        var coalescedFrames = 0
        var nextLockCheck = ContinuousClock.now
    }

    private let lock = NSLock()
    private let initialMediaTimeout: Duration
    private var generation: UInt64 = 0
    private var mediaGeneration: UInt64 = 0
    private var grant: Grant?
    private var stream: Stream?
    private var closed = false

    init(initialMediaTimeout: Duration = .seconds(10)) {
        self.initialMediaTimeout = initialMediaTimeout
    }

    func start(_ id: UInt64, runtime: any HostRuntime,
               onRevocation: @escaping @Sendable (InputSharingStatus) async -> Void) -> InputSharingStatus {
        lock.withLock {
            guard !closed, id > generation else { return .unavailable }
            releaseLocked()
            generation = id
            guard !runtime.isScreenLocked() else { return .locked }
            do {
                let sink = try Decoder.open(runtime)
                grant = Grant(sink: sink, runtime: runtime, revoke: onRevocation)
                return updateDemandLocked(sink, runtime: runtime)
            } catch CameraRedirectionError.busy, MicrophoneRedirectionError.busy {
                return .busy
            } catch {
                return .unavailable
            }
        }
    }

    /// A start or reader notification can wait behind other control writes.
    /// Never ask the viewer to start capture for a retired grant or stream.
    func shouldSend(_ status: InputSharingStatus, generation id: UInt64) -> Bool {
        lock.withLock {
            switch status {
            case .ready(let streamID):
                return generation == id && stream?.id == streamID
            case .standby:
                return generation == id && grant != nil
            case .busy, .unavailable, .locked:
                return true
            }
        }
    }

    /// The polling loop must not send a change ahead of the initial reply.
    func didSendInitialStatus(_ id: UInt64) {
        lock.withLock { if generation == id { grant?.acknowledged = true } }
    }

    func refreshDemand() -> (UInt64, InputSharingStatus)? {
        lock.withLock {
            guard let grant, grant.acknowledged else { return nil }
            let wasActive = stream != nil
            let status = updateDemandLocked(grant.sink, runtime: grant.runtime)
            guard self.grant == nil || wasActive != (stream != nil) else { return nil }
            return (generation, status)
        }
    }

    private func updateDemandLocked(_ sink: any HostInputSink<Decoder.Frame>,
                                    runtime: any HostRuntime) -> InputSharingStatus {
        do {
            let reading = try sink.hasReaders()
            // Opening a sink and polling other devices can outlive the session
            // loop's lock-screen snapshot. Recheck before issuing a fresh grant.
            if reading, stream == nil, runtime.isScreenLocked() {
                releaseLocked()
                return .locked
            }
            guard reading else {
                pauseLocked()
                return .standby
            }
            if let stream { return .ready(mediaGeneration: stream.id) }
            let decoder = try Decoder()
            mediaGeneration += 1
            let id = mediaGeneration
            let (packets, input) = AsyncStream.makeStream(
                of: QueuedPacket.self, bufferingPolicy: .bufferingNewest(Decoder.bufferCapacity)
            )
            let worker = Task { [weak self] in
                var nextWrite = ContinuousClock.now
                var pending: Decoder.Frame?
                for await (number, packet) in packets {
                    guard !Task.isCancelled, let self else { break }
                    do {
                        let decoded = try decoder.decode(packet)
                        guard let frame = decoded ?? pending else { continue }
                        let locked = try self.lock.withLock {
                            guard let stream = self.stream, stream.id == id, let grant = self.grant else { return false }
                            let now = ContinuousClock.now
                            if now >= stream.nextLockCheck {
                                if grant.runtime.isScreenLocked() { return true }
                                self.stream?.nextLockCheck = now.advanced(by: .milliseconds(50))
                            }
                            if decoded != nil {
                                self.stream?.decodedFrames += 1
                                if pending != nil { self.stream?.coalescedFrames += 1 }
                            }
                            // Decode every reference. Keep the newest successful
                            // picture until the queue drains, even if its tail
                            // doesn't decode, or write sooner during a long burst.
                            if number < stream.receivedPackets, now < nextWrite {
                                pending = frame
                                return false
                            }
                            pending = nil
                            try grant.sink.write(frame)
                            nextWrite = now.advanced(by: Decoder.catchUpInterval)
                            if let watchdog = stream.watchdog {
                                inputLog.notice("\(String(describing: Decoder.self), privacy: .public) delivered its first frame to the virtual device")
                                watchdog.cancel()
                                self.stream?.watchdog = nil
                            }
                            return false
                        }
                        if locked {
                            await self.revoke(id, status: .locked)
                            break
                        }
                    } catch {
                        await self.revoke(id, status: .unavailable)
                        break
                    }
                }
            }
            let watchdog = Task { [weak self, initialMediaTimeout] in
                do { try await Task.sleep(for: initialMediaTimeout) } catch { return }
                await self?.revoke(id, status: .unavailable, onlyIfWaiting: true)
            }
            stream = Stream(id: id, input: input, worker: worker, watchdog: watchdog)
            inputLog.notice("\(String(describing: Decoder.self), privacy: .public) requested by a reader")
            return .ready(mediaGeneration: id)
        } catch {
            releaseLocked()
            return .unavailable
        }
    }

    func enqueue(_ data: Data) {
        guard let (id, packet) = try? Decoder.unpack(data) else { return }
        lock.withLock {
            guard let stream, stream.id == id else { return }
            let number = stream.receivedPackets + 1
            self.stream?.receivedPackets = number
            if case .dropped = stream.input.yield((number, packet)) {
                self.stream?.droppedPackets += 1
            }
        }
    }

    private func revoke(_ id: UInt64, status: InputSharingStatus, onlyIfWaiting: Bool = false) async {
        let retired = lock.withLock { () -> Grant? in
            guard stream?.id == id, !onlyIfWaiting || stream?.watchdog != nil else { return nil }
            let retired = grant
            // Don't cancel the task that still needs to send the revocation.
            if onlyIfWaiting { stream?.watchdog = nil }
            releaseLocked()
            return retired
        }
        await retired?.revoke(status)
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

    private func pauseLocked() {
        guard let stream else { return }
        inputLog.notice("""
            \(String(describing: Decoder.self), privacy: .public) stopped after \(stream.decodedFrames, privacy: .public) decoded frames \
            (\(stream.receivedPackets, privacy: .public) received, \(stream.droppedPackets, privacy: .public) queue drops, \
            \(stream.coalescedFrames, privacy: .public) coalesced)
            """)
        self.stream = nil
        stream.watchdog?.cancel()
        stream.input.finish()
        stream.worker.cancel()
    }

    @discardableResult
    private func releaseLocked() -> Bool {
        guard let grant else { return false }
        self.grant = nil
        pauseLocked()
        grant.sink.close()
        return true
    }

    deinit { close() }
}
