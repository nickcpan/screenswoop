import AudioToolbox
import AVFAudio
import Foundation
import OSLog
import SwiftDeskClient
import os

private let audioLogger = Logger(subsystem: "xyz.pan1c.remote", category: "audio")

/// Ultra-low-latency Opus decoder and real-time CoreAudio player for iOS/iPadOS.
/// Decodes raw Opus packets via Apple's AudioToolbox (`kAudioFormatOpus`) on a
/// dedicated high-priority serial queue and feeds an `AVAudioSourceNode` via a
/// pre-allocated ring buffer with lock-free/try-lock reads and 5ms de-click transitions.
final class MobileAudioPlayer: @unchecked Sendable {
    private static let maxOpusFrameSamples = 2880 // 60ms @ 48kHz
    private static let bufferDurationMs = 300
    private static let highWaterMs = 120
    private static let targetWaterMs = 40
    private static let declickMs = 5
    private static let maxPendingAudioAge = Duration.milliseconds(120)

    private let decodeQueue = DispatchQueue(
        label: "xyz.pan1c.remote.audio.decode",
        qos: .userInteractive
    )
    private let pendingAudio = MobileAudioPendingWork(limit: 6)
    private let audioSessionID = UUID()
    private let ring: FloatRingBuffer
    private var converter: AudioConverterRef?
    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var configuredRate: UInt32 = 0
    private var configuredChannels: UInt16 = 0
    private var decodeScratch: [Float] = []
    private var lastTrimCheck: ContinuousClock.Instant?
    private var minWindowOccupied = Int.max
    private var isStopped = true
    private var recovery = MobilePlaybackRecovery()
    private var ownsPlaybackSession = false
    private var needsPlaybackActivation = true
    private var engineNeedsRebuild = false
    private var lastPlaybackFailure: ContinuousClock.Instant?
    private var observers: [NSObjectProtocol] = []
    private var engineConfigObserver: NSObjectProtocol?

    init() {
        self.ring = FloatRingBuffer(capacity: 48_000 * 2 * Self.bufferDurationMs / 1_000)
        installSessionObservers()
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        if let engineConfigObserver {
            NotificationCenter.default.removeObserver(engineConfigObserver)
        }
        let playbackID = ownsPlaybackSession ? audioSessionID : nil
        guard engine != nil || converter != nil || playbackID != nil else { return }
        // Audio I/O may be stalled during a route switch. Release its resources
        // on the audio queue even if the last owner is on the main thread.
        let resources = PlaybackResources(engine: engine, sourceNode: sourceNode, converter: converter)
        decodeQueue.async {
            resources.release()
            if let playbackID { MobileAudioSession.shared.endPlayback(playbackID) }
        }
    }

    func handlePacket(_ data: Data, sampleRate: UInt32, channels: UInt16) {
        guard !data.isEmpty, sampleRate > 0, (1...2).contains(channels) else { return }
        pendingAudio.enqueue(on: decodeQueue, expiresAt: .now + Self.maxPendingAudioAge) { [weak self] in
            self?.processPacketOnQueue(data, sampleRate: sampleRate, channels: channels)
        }
    }

    func enqueuePCM(_ samples: [Float], sampleRate: UInt32 = 48_000, channels: UInt16 = 2) {
        guard !samples.isEmpty, sampleRate > 0, (1...2).contains(channels) else { return }
        pendingAudio.enqueue(on: decodeQueue, expiresAt: .now + Self.maxPendingAudioAge) { [weak self] in
            self?.processPCMOnQueue(samples, sampleRate: sampleRate, channels: channels)
        }
    }

    private func processPCMOnQueue(_ samples: [Float], sampleRate: UInt32, channels: UInt16) {
        guard ensurePlaybackOnQueue(sampleRate: sampleRate, channels: channels) else { return }
        let occupied = samples.withUnsafeBufferPointer { ptr in
            ring.push(ptr.baseAddress!, count: samples.count)
        }
        trimDriftIfNeeded(occupied: occupied, sampleRate: Int(sampleRate), channels: Int(channels))
    }

    func stop() {
        decodeQueue.async { [weak self] in
            guard let self else { return }
            self.isStopped = true
            self.recovery = MobilePlaybackRecovery()
            self.teardownEngineOnQueue()
            if self.ownsPlaybackSession {
                MobileAudioSession.shared.endPlayback(self.audioSessionID)
                self.ownsPlaybackSession = false
            }
            self.needsPlaybackActivation = true
            self.lastPlaybackFailure = nil
        }
    }

    // A suspended app can miss the end notification. Allow the next packet
    // to reactivate playback without touching microphone sharing.
    func resumeAfterInterruption() {
        decodeQueue.async { [weak self] in self?.recovery.resume() }
    }

    private func installSessionObservers() {
        let center = NotificationCenter.default
        observers.append(
            center.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: nil,
                queue: nil
            ) { [weak self] note in
                guard let self,
                      let info = note.userInfo,
                      let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: rawType)
                else { return }
                self.decodeQueue.async { [weak self] in
                    guard let self else { return }
                    if type == .began {
                        self.recovery.interrupt()
                        self.needsPlaybackActivation = true
                        self.ring.clear()
                        self.engine?.pause()
                    } else if type == .ended {
                        self.recovery.resume()
                    }
                }
            }
        )
        observers.append(
            center.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                guard let self else { return }
                self.decodeQueue.async { [weak self] in
                    guard let self, !self.isStopped, self.engine?.isRunning != true else { return }
                    self.recovery.routeChanged()
                }
            }
        )
    }

    private func processPacketOnQueue(_ data: Data, sampleRate: UInt32, channels: UInt16) {
        guard ensurePlaybackOnQueue(sampleRate: sampleRate, channels: channels),
              let converter else { return }

        let channelCount = Int(channels)
        let maxFrames = Self.maxOpusFrameSamples
        let requiredScratch = maxFrames * channelCount
        if decodeScratch.count < requiredScratch {
            decodeScratch = [Float](repeating: 0, count: requiredScratch)
        }

        let decodedFrames: Int = data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress, rawBuffer.count > 0 else { return 0 }
            let packetDesc = AudioStreamPacketDescription(
                mStartOffset: 0,
                mVariableFramesInPacket: 0,
                mDataByteSize: UInt32(rawBuffer.count)
            )
            var inputState = OpusInputState(
                data: baseAddress,
                byteSize: UInt32(rawBuffer.count),
                packetDesc: packetDesc,
                consumed: false
            )
            var ioOutputDataPacketSize = UInt32(maxFrames)
            let status: OSStatus = decodeScratch.withUnsafeMutableBytes { outBytes in
                var outBufferList = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: UInt32(channelCount),
                        mDataByteSize: UInt32(outBytes.count),
                        mData: outBytes.baseAddress
                    )
                )
                return withUnsafeMutablePointer(to: &inputState) { statePtr in
                    AudioConverterFillComplexBuffer(
                        converter,
                        opusInputDataProc,
                        statePtr,
                        &ioOutputDataPacketSize,
                        &outBufferList,
                        nil
                    )
                }
            }
            // AudioConverter returns noErr or our sentinel end-of-packet status (1) once the single packet is consumed.
            if status != noErr && status != opusPacketConsumedStatus {
                return 0
            }
            return Int(ioOutputDataPacketSize)
        }

        guard decodedFrames > 0 else { return }
        let sampleCount = decodedFrames * channelCount
        let occupied = decodeScratch.withUnsafeBufferPointer { ptr in
            ring.push(ptr.baseAddress!, count: sampleCount)
        }
        trimDriftIfNeeded(occupied: occupied, sampleRate: Int(sampleRate), channels: channelCount)
    }

    private func trimDriftIfNeeded(occupied: Int, sampleRate: Int, channels: Int) {
        minWindowOccupied = min(minWindowOccupied, occupied)
        let now = ContinuousClock.now
        guard let last = lastTrimCheck else {
            lastTrimCheck = now
            return
        }
        guard now - last >= .seconds(2) else { return }
        lastTrimCheck = now
        let observedMin = minWindowOccupied
        minWindowOccupied = Int.max

        let samplesPerSec = sampleRate * channels
        let highWater = samplesPerSec * Self.highWaterMs / 1_000
        let targetWater = samplesPerSec * Self.targetWaterMs / 1_000
        guard observedMin > highWater, channels > 0 else { return }
        let skip = ((observedMin - targetWater) / channels) * channels
        if skip > 0 {
            ring.skip(skip, minRemaining: targetWater)
        }
    }

    private func ensurePlaybackOnQueue(sampleRate: UInt32, channels: UInt16) -> Bool {
        isStopped = false
        guard !recovery.interrupted else { return false }
        let rebuild = engineNeedsRebuild || configuredRate != sampleRate || configuredChannels != channels
        if !rebuild, !needsPlaybackActivation, engine?.isRunning == true { return true }

        guard recovery.beginAttempt() else { return false }

        if needsPlaybackActivation {
            do {
                try MobileAudioSession.shared.beginPlayback(audioSessionID)
                ownsPlaybackSession = true
                needsPlaybackActivation = false
            } catch {
                recordPlaybackFailure("session activation", code: (error as NSError).code)
                return false
            }
        }

        if rebuild || engine == nil {
            return configureOnQueue(sampleRate: sampleRate, channels: channels)
        }
        guard let engine else { return false }
        if engine.isRunning { return true }
        ring.clear()
        do {
            try engine.start()
            return true
        } catch {
            engineNeedsRebuild = true
            needsPlaybackActivation = true
            recordPlaybackFailure("engine restart", code: (error as NSError).code)
            return false
        }
    }

    private func recordPlaybackFailure(_ operation: String, code: Int) {
        let now = ContinuousClock.now
        if let lastPlaybackFailure, now - lastPlaybackFailure < .seconds(5) { return }
        lastPlaybackFailure = now
        audioLogger.error("Mobile audio \(operation, privacy: .public) failed with code \(code, privacy: .public)")
    }

    private func configureOnQueue(sampleRate: UInt32, channels: UInt16) -> Bool {
        teardownEngineOnQueue()

        var inDesc = AudioStreamBasicDescription(
            mSampleRate: Float64(sampleRate),
            mFormatID: kAudioFormatOpus,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 0,
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 0,
            mReserved: 0
        )
        var outDesc = AudioStreamBasicDescription(
            mSampleRate: Float64(sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(channels) * 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(channels) * 4,
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var newConverter: AudioConverterRef?
        let status = AudioConverterNew(&inDesc, &outDesc, &newConverter)
        guard status == noErr, let newConverter else {
            recordPlaybackFailure("decoder setup", code: Int(status))
            return false
        }

        let capacity = Int(sampleRate) * Int(channels) * Self.bufferDurationMs / 1_000
        ring.reset(capacity: capacity)

        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(sampleRate),
            channels: AVAudioChannelCount(channels),
            interleaved: false
        ) else {
            AudioConverterDispose(newConverter)
            return false
        }

        let channelCount = Int(channels)
        let declickFrames = max(1, Int(sampleRate) * Self.declickMs / 1_000)
        let ringRef = self.ring
        let renderState = RenderState(channels: channelCount, declickFrames: declickFrames)

        let node = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            renderState.render(
                into: UnsafeMutableAudioBufferListPointer(audioBufferList),
                frameCount: Int(frameCount),
                ring: ringRef
            )
            return noErr
        }

        let newEngine = AVAudioEngine()
        let outputFormat = newEngine.outputNode.outputFormat(forBus: 0)
        guard outputFormat.sampleRate > 0, outputFormat.channelCount > 0 else {
            AudioConverterDispose(newConverter)
            recordPlaybackFailure("output format", code: 0)
            return false
        }
        newEngine.attach(node)
        newEngine.connect(node, to: newEngine.mainMixerNode, format: format)
        do {
            try newEngine.start()
        } catch {
            needsPlaybackActivation = true
            recordPlaybackFailure("engine start", code: (error as NSError).code)
            AudioConverterDispose(newConverter)
            return false
        }

        converter = newConverter
        engine = newEngine
        sourceNode = node
        engineConfigObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: newEngine,
            queue: nil
        ) { [weak self, weak newEngine] _ in
            guard let self else { return }
            self.decodeQueue.async { [weak self, weak newEngine] in
                guard let self, let newEngine, self.engine === newEngine,
                      !self.isStopped, !self.engineNeedsRebuild
                else { return }
                self.engineNeedsRebuild = true
                self.ring.clear()
                self.recovery.routeChanged()
            }
        }
        configuredRate = sampleRate
        configuredChannels = channels
        lastTrimCheck = nil
        minWindowOccupied = Int.max
        return true
    }

    private func teardownEngineOnQueue() {
        if let engineConfigObserver {
            NotificationCenter.default.removeObserver(engineConfigObserver)
            self.engineConfigObserver = nil
        }
        PlaybackResources(engine: engine, sourceNode: sourceNode, converter: converter).release()
        engine = nil
        sourceNode = nil
        converter = nil
        ring.clear()
        engineNeedsRebuild = false
        configuredRate = 0
        configuredChannels = 0
        lastTrimCheck = nil
        minWindowOccupied = Int.max
    }

    private struct PlaybackResources: @unchecked Sendable {
        let engine: AVAudioEngine?
        let sourceNode: AVAudioSourceNode?
        let converter: AudioConverterRef?

        func release() {
            if let engine {
                engine.stop()
                if let sourceNode { engine.detach(sourceNode) }
            }
            if let converter { AudioConverterDispose(converter) }
        }
    }
}

/// Owned by the decode queue. Route notifications can arrive in bursts.
struct MobilePlaybackRecovery {
    private(set) var interrupted = false
    private var retryAfter: ContinuousClock.Instant?

    mutating func interrupt() { interrupted = true }

    mutating func resume(at now: ContinuousClock.Instant = .now) {
        guard interrupted else { return }
        interrupted = false
        routeChanged(at: now)
    }

    mutating func routeChanged(at now: ContinuousClock.Instant = .now) {
        let settled = now + .milliseconds(150)
        retryAfter = max(retryAfter ?? settled, settled)
    }

    mutating func beginAttempt(at now: ContinuousClock.Instant = .now) -> Bool {
        guard !interrupted, retryAfter.map({ now >= $0 }) ?? true else { return false }
        // A newly started engine can immediately invalidate during a handoff.
        retryAfter = now + .seconds(1)
        return true
    }
}

/// Limits queued media without blocking the tunnel reader on the playback queue.
final class MobileAudioPendingWork: Sendable {
    private let slots: DispatchSemaphore

    init(limit: Int) {
        slots = DispatchSemaphore(value: limit)
    }

    @discardableResult
    func enqueue(
        on queue: DispatchQueue,
        expiresAt: ContinuousClock.Instant,
        _ operation: @escaping @Sendable () -> Void
    ) -> Bool {
        guard slots.wait(timeout: .now()) == .success else { return false }
        queue.async { [slots] in
            defer { slots.signal() }
            guard ContinuousClock.now < expiresAt else { return }
            operation()
        }
        return true
    }
}

private let opusPacketConsumedStatus: OSStatus = 1

private struct OpusInputState {
    let data: UnsafeRawPointer
    let byteSize: UInt32
    var packetDesc: AudioStreamPacketDescription
    var consumed: Bool
}

private let opusInputDataProc: AudioConverterComplexInputDataProc = { _, ioNumberDataPackets, ioData, outDataPacketDescription, inUserData in
    guard let inUserData else {
        ioNumberDataPackets.pointee = 0
        return opusPacketConsumedStatus
    }
    let state = inUserData.assumingMemoryBound(to: OpusInputState.self)
    if state.pointee.consumed {
        ioNumberDataPackets.pointee = 0
        return opusPacketConsumedStatus
    }
    state.pointee.consumed = true
    ioNumberDataPackets.pointee = 1
    ioData.pointee.mNumberBuffers = 1
    ioData.pointee.mBuffers.mNumberChannels = 0
    ioData.pointee.mBuffers.mDataByteSize = state.pointee.byteSize
    ioData.pointee.mBuffers.mData = UnsafeMutableRawPointer(mutating: state.pointee.data)
    if let outDataPacketDescription {
        outDataPacketDescription.pointee = withUnsafeMutablePointer(to: &state.pointee.packetDesc) { $0 }
    }
    return noErr
}

private final class FloatRingBuffer: @unchecked Sendable {
    private var lock = os_unfair_lock_s()
    private var storage: [Float]
    private var readIndex = 0
    private var writeIndex = 0
    private var count = 0
    private var discontinuityGen: UInt64 = 0

    init(capacity: Int) {
        self.storage = [Float](repeating: 0, count: max(1, capacity))
    }

    func reset(capacity: Int) {
        os_unfair_lock_lock(&lock)
        if storage.count != capacity {
            storage = [Float](repeating: 0, count: max(1, capacity))
        }
        readIndex = 0
        writeIndex = 0
        count = 0
        discontinuityGen &+= 1
        os_unfair_lock_unlock(&lock)
    }

    func clear() {
        os_unfair_lock_lock(&lock)
        readIndex = 0
        writeIndex = 0
        count = 0
        discontinuityGen &+= 1
        os_unfair_lock_unlock(&lock)
    }

    func push(_ samples: UnsafePointer<Float>, count incoming: Int) -> Int {
        guard incoming > 0 else { return 0 }
        os_unfair_lock_lock(&lock)
        let cap = storage.count
        var srcOffset = 0
        var remaining = incoming
        if remaining >= cap {
            srcOffset = remaining - cap
            remaining = cap
            readIndex = 0
            writeIndex = 0
            count = 0
            discontinuityGen &+= 1
        } else if count + remaining > cap {
            let dropCount = count + remaining - cap
            readIndex = (readIndex + dropCount) % cap
            count -= dropCount
            discontinuityGen &+= 1
        }
        let firstChunk = min(remaining, cap - writeIndex)
        storage.withUnsafeMutableBufferPointer { dst in
            dst.baseAddress!.advanced(by: writeIndex).update(from: samples.advanced(by: srcOffset), count: firstChunk)
            let secondChunk = remaining - firstChunk
            if secondChunk > 0 {
                dst.baseAddress!.update(from: samples.advanced(by: srcOffset + firstChunk), count: secondChunk)
            }
        }
        writeIndex = (writeIndex + remaining) % cap
        count += remaining
        let occupied = count
        os_unfair_lock_unlock(&lock)
        return occupied
    }

    func skip(_ samples: Int, minRemaining: Int) {
        os_unfair_lock_lock(&lock)
        if count > minRemaining + samples {
            readIndex = (readIndex + samples) % storage.count
            count -= samples
            discontinuityGen &+= 1
        }
        os_unfair_lock_unlock(&lock)
    }

    func tryPop(into dest: UnsafeMutablePointer<Float>, maxSamples: Int, channels: Int) -> (Int, UInt64) {
        guard os_unfair_lock_trylock(&lock) else { return (0, 0) }
        let aligned = (min(count, maxSamples) / channels) * channels
        let gen = discontinuityGen
        if aligned > 0 {
            let cap = storage.count
            let firstChunk = min(aligned, cap - readIndex)
            storage.withUnsafeBufferPointer { src in
                dest.update(from: src.baseAddress!.advanced(by: readIndex), count: firstChunk)
                let secondChunk = aligned - firstChunk
                if secondChunk > 0 {
                    dest.advanced(by: firstChunk).update(from: src.baseAddress!, count: secondChunk)
                }
            }
            readIndex = (readIndex + aligned) % cap
            count -= aligned
        }
        os_unfair_lock_unlock(&lock)
        return (aligned, gen)
    }
}

private final class RenderState: @unchecked Sendable {
    private let channels: Int
    private let declickFrames: Int
    private var scratch: [Float]
    private var transitionStart: [Float]
    private var lastOutput: [Float]
    private var transitionFrame: Int
    private var hadInput = false
    private var observedGen: UInt64 = 0

    init(channels: Int, declickFrames: Int) {
        self.channels = channels
        self.declickFrames = max(1, declickFrames)
        self.scratch = [Float](repeating: 0, count: 4096 * channels)
        self.transitionStart = [Float](repeating: 0, count: channels)
        self.lastOutput = [Float](repeating: 0, count: channels)
        self.transitionFrame = self.declickFrames
    }

    func render(into buffers: UnsafeMutableAudioBufferListPointer, frameCount: Int, ring: FloatRingBuffer) {
        let wantedSamples = min(frameCount * channels, scratch.count)
        let (popped, gen) = scratch.withUnsafeMutableBufferPointer { ptr in
            ring.tryPop(into: ptr.baseAddress!, maxSamples: wantedSamples, channels: channels)
        }
        if gen != 0 && gen != observedGen {
            observedGen = gen
            for c in 0..<channels { transitionStart[c] = lastOutput[c] }
            transitionFrame = 0
        }
        let availableFrames = popped / channels
        let bufferCount = min(buffers.count, channels)

        for frame in 0..<frameCount {
            let hasInput = frame < availableFrames
            if hasInput != hadInput {
                for c in 0..<channels { transitionStart[c] = lastOutput[c] }
                transitionFrame = 0
                hadInput = hasInput
            }
            let weight: Float
            if transitionFrame < declickFrames {
                transitionFrame += 1
                weight = Float(transitionFrame) / Float(declickFrames)
            } else {
                weight = 1.0
            }
            let invWeight = 1.0 - weight
            let srcBase = frame * channels
            for c in 0..<bufferCount {
                let target: Float = hasInput ? scratch[srcBase + c] : 0.0
                let sample = transitionStart[c] * invWeight + target * weight
                lastOutput[c] = sample
                if let ptr = buffers[c].mData?.assumingMemoryBound(to: Float.self) {
                    ptr[frame] = sample
                }
            }
        }
    }
}
