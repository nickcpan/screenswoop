// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

#if os(macOS)
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import IOKit.pwr_mgt
@preconcurrency import ScreenCaptureKit
import SwiftDeskCore

public enum ScreenCaptureError: Error, LocalizedError {
    case permissionDenied
    case noDisplayAvailable
    case streamFailed(String)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Screen Recording permission is required to share this Mac's screen."
        case .noDisplayAvailable:
            return "No active display is available for capture."
        case .streamFailed(let msg):
            return "ScreenCaptureKit stream failed: \(msg)"
        }
    }
}

/// Captures the selected display and system audio using ScreenCaptureKit.
final class PublicScreenCaptureSource: NSObject, @unchecked Sendable {
    private let stateLock = NSLock()
    private let videoQueue = DispatchQueue(label: "com.swiftdesk.capture.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "com.swiftdesk.capture.audio", qos: .userInteractive)

    private var stream: SCStream?
    private weak var retiringStream: SCStream?
    private var interruption = StopReason()
    private var currentDisplayID: CGDirectDisplayID?
    private var currentCaptureWidth: Int = 1920
    private var currentCaptureHeight: Int = 1080
    private var currentScalePercent: UInt16 = 200
    private var targetFPS: Int = 60
    private var lastVideoEmitNanos: UInt64 = 0
    private var lastPixelBuffer: CVPixelBuffer?
    private var lastFramePTS: CMTime = .zero
    private var audioEnabled: Bool = true
    private var onVideoFrame: (@Sendable (CVPixelBuffer, CMTime, UInt16) -> Void)?
    private var onAudioPCM: (@Sendable ([Float], UInt64) -> Void)?
    private var audioAccumulator: [Float] = []
    private var sleepAssertionID: IOPMAssertionID = 0

    var onActiveDisplayChanged: (@Sendable (CGDirectDisplayID) -> Void)?

    static func hasScreenRecordingPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    static func requestScreenRecordingPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    var activeDisplayID: CGDirectDisplayID? {
        stateLock.withLock { currentDisplayID }
    }

    // A stopped sample may precede the delegate's reason. Give an explicit user stop
    // priority, while still recovering when ScreenCaptureKit never calls the delegate.
    struct StopReason {
        private(set) var error: Error?
        private(set) var deadline: ContinuousClock.Instant?

        mutating func stoppedFrame(at now: ContinuousClock.Instant = .now) {
            guard error == nil else { return }
            error = ScreenCaptureError.streamFailed("Display capture stopped.")
            deadline = now.advanced(by: .milliseconds(500))
        }

        mutating func didStop(_ reason: Error) {
            if let error, !PublicScreenCaptureSource.canRetry(error) { return }
            error = reason
            deadline = nil
        }

        mutating func prepareForRestart() throws {
            if let error, !PublicScreenCaptureSource.canRetry(error) { throw error }
            self = StopReason()
        }
    }

    func resolvedInterruption() async throws -> Error? {
        if let deadline = stateLock.withLock({ interruption.deadline }) {
            try await Task.sleep(until: deadline, clock: .continuous)
        }
        return stateLock.withLock { interruption.error }
    }

    static func isStopStatus(_ rawValue: Int) -> Bool {
        // ScreenCaptureKit also logs "Stopping stream due to stream frameStatus=7" on
        // display removal. Some systems consume that frame internally, so the worker
        // independently checks whether the bound display still exists.
        rawValue == SCFrameStatus.stopped.rawValue || rawValue == 7
    }

    static func canRetry(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let error = error as? ScreenCaptureError, case .permissionDenied = error { return false }
        guard let error = error as? SCStreamError else { return true }
        switch error.code {
        case .userStopped, .userDeclined, .missingEntitlements: return false
        default: return true
        }
    }

    var currentCaptureMetrics: (width: Int, height: Int, scaleFactor: Double) {
        stateLock.withLock {
            (currentCaptureWidth, currentCaptureHeight, Double(currentScalePercent) / 100.0)
        }
    }

    /// Called once per new viewer, never on a retry within the same session.
    func configureSession(
        targetFPS: Int,
        audioEnabled: Bool,
        onVideoFrame: @escaping @Sendable (CVPixelBuffer, CMTime, UInt16) -> Void,
        onAudioPCM: @escaping @Sendable ([Float], UInt64) -> Void
    ) throws {
        guard Self.hasScreenRecordingPermission() else {
            throw ScreenCaptureError.permissionDenied
        }
        stateLock.withLock {
            self.retiringStream = nil
            self.interruption = StopReason()
            self.targetFPS = max(15, min(targetFPS, 120))
            self.lastVideoEmitNanos = 0
            self.audioEnabled = audioEnabled
            self.onVideoFrame = onVideoFrame
            self.onAudioPCM = onAudioPCM
            self.audioAccumulator.removeAll(keepingCapacity: true)
        }
    }

    func updateTargetFPS(_ fps: Int) async {
        let clamped = max(15, min(fps, 120))
        let snapshot = stateLock.withLock { () -> (SCStream?, Int, Int, Bool) in
            self.targetFPS = clamped
            self.lastVideoEmitNanos = 0
            return (self.stream, self.currentCaptureWidth, self.currentCaptureHeight, self.audioEnabled)
        }
        guard let activeStream = snapshot.0 else { return }
        let config = SCStreamConfiguration()
        config.width = snapshot.1
        config.height = snapshot.2
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(clamped))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.queueDepth = 3
        config.showsCursor = false
        config.capturesAudio = snapshot.3
        config.sampleRate = Int(AudioToolboxEncoder.sampleRate)
        config.channelCount = Int(AudioToolboxEncoder.channels)
        try? await activeStream.updateConfiguration(config)
    }

    func reemitLastFrame() {
        videoQueue.async { [weak self] in
            guard let self else { return }
            let snapshot = stateLock.withLock {
                (self.lastPixelBuffer, self.lastFramePTS, self.currentScalePercent, self.onVideoFrame)
            }
            guard let pb = snapshot.0, let cb = snapshot.3 else { return }
            let bumpedPTS = CMTimeAdd(snapshot.1, CMTime(value: 1, timescale: 1000))
            cb(pb, bumpedPTS, snapshot.2)
        }
    }

    func stop() async {
        let (active, assertion) = stateLock.withLock { () -> (SCStream?, IOPMAssertionID) in
            let s = stream
            let a = sleepAssertionID
            if let s { retiringStream = s }
            stream = nil
            currentDisplayID = nil
            lastPixelBuffer = nil
            audioAccumulator.removeAll(keepingCapacity: true)
            sleepAssertionID = 0
            return (s, a)
        }
        if assertion != 0 {
            IOPMAssertionRelease(assertion)
        }
        if let active {
            try? await active.stopCapture()
        }
    }

    /// Starts or updates the capture stream for the requested display.
    func startCaptureStream(displayID: UInt32?, waitForRequestedDisplay: Bool = false,
                            expectedMode: VirtualDisplayGeometry? = nil) async throws {
        try Task.checkCancellation()
        if let error = try await resolvedInterruption(), !Self.canRetry(error) { throw error }
        Self.wakeDisplaysIfNeeded()
        stateLock.withLock {
            if self.sleepAssertionID == 0 {
                var id: IOPMAssertionID = 0
                if IOPMAssertionCreateWithName(
                    kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                    IOPMAssertionLevel(kIOPMAssertionLevelOn),
                    "ScreenSwoop active remote session" as CFString,
                    &id
                ) == kIOReturnSuccess {
                    self.sleepAssertionID = id
                }
            }
        }

        var content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        func matches(_ display: SCDisplay) -> Bool {
            guard display.displayID == displayID else { return false }
            guard let expectedMode else { return true }
            return display.width == expectedMode.logicalWidth && display.height == expectedMode.logicalHeight
        }
        if waitForRequestedDisplay, displayID != nil, !content.displays.contains(where: matches) {
            for _ in 0..<15 {
                try await Task.sleep(for: .milliseconds(100))
                if let refreshed = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) {
                    content = refreshed
                    if refreshed.displays.contains(where: matches) { break }
                }
            }
        }

        let selected: SCDisplay
        if let match = content.displays.first(where: matches) {
            selected = match
        } else if displayID != nil && displayID != 0 {
            throw ScreenCaptureError.noDisplayAvailable
        } else if let primary = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) {
            selected = primary
        } else if let first = content.displays.first {
            selected = first
        } else {
            throw ScreenCaptureError.noDisplayAvailable
        }

        let mode = CGDisplayCopyDisplayMode(selected.displayID)
        let (pixelW, pixelH) = Self.clampCaptureSize(
            width: expectedMode?.pixelWidth ?? mode?.pixelWidth ?? selected.width,
            height: expectedMode?.pixelHeight ?? mode?.pixelHeight ?? selected.height
        )
        let scale = selected.width > 0 ? Double(pixelW) / Double(selected.width) : 2.0
        let scalePercent = UInt16(clamping: Int((max(1.0, scale) * 100).rounded()))

        let (fps, wantAudio, existing) = stateLock.withLock { (targetFPS, audioEnabled, stream) }
        func commitSelection(_ selectedStream: SCStream) async throws {
            if let error = try await resolvedInterruption() { throw error }
            try stateLock.withLock {
                guard self.stream === selectedStream else { throw CancellationError() }
                // A stream can stop before its start completion handler returns success.
                // Count that against the current retry budget, even for transient stops.
                if let error = interruption.error { throw error }
                self.currentDisplayID = selected.displayID
                self.currentCaptureWidth = pixelW
                self.currentCaptureHeight = pixelH
                self.currentScalePercent = scalePercent
            }
            onActiveDisplayChanged?(selected.displayID)
        }

        let filter = SCContentFilter(display: selected, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = pixelW
        config.height = pixelH
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.queueDepth = 3
        config.showsCursor = false
        config.capturesAudio = wantAudio
        config.sampleRate = Int(AudioToolboxEncoder.sampleRate)
        config.channelCount = Int(AudioToolboxEncoder.channels)

        if let existing {
            stateLock.withLock {
                lastPixelBuffer = nil
                lastVideoEmitNanos = 0
            }
            try await existing.updateContentFilter(filter)
            try await existing.updateConfiguration(config)
            try await commitSelection(existing)
            return
        }

        let newStream = SCStream(filter: filter, configuration: config, delegate: self)
        try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        if wantAudio {
            // If audio capture fails, continue with video only.
            if (try? newStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)) == nil {
                config.capturesAudio = false
                try? await newStream.updateConfiguration(config)
            }
        }
        // The delegate (and the only frame of a static login screen) can arrive before start returns.
        try Task.checkCancellation()
        try stateLock.withLock {
            try interruption.prepareForRestart()
            stream = newStream
            currentScalePercent = scalePercent
            lastVideoEmitNanos = 0
            lastPixelBuffer = nil
        }
        var started = false
        do {
            try await newStream.startCapture()
            started = true
            try await commitSelection(newStream)
        } catch {
            let reason = stateLock.withLock { () -> Error in
                if stream === newStream {
                    retiringStream = newStream
                    stream = nil
                    lastPixelBuffer = nil
                }
                if let reason = interruption.error, !Self.canRetry(reason) { return reason }
                return error
            }
            // A concurrent shutdown can retire the stream while startCapture is suspended.
            if started { try? await newStream.stopCapture() }
            throw reason
        }
    }

    static func wakeDisplaysIfNeeded() {
        var assertionID: IOPMAssertionID = 0
        IOPMAssertionDeclareUserActivity(
            "ScreenSwoop remote session" as CFString,
            kIOPMUserActiveLocal,
            &assertionID
        )
    }

    /// Caps capture resolution to Apple Silicon hardware HEVC encoder limits (max 3840px on the
    /// longest side, even dimensions) while preserving exact aspect ratio.
    static func clampCaptureSize(width: Int, height: Int, maxLongestSide: Int = 3840) -> (Int, Int) {
        let w = max(64, width)
        let h = max(64, height)
        let longest = max(w, h)
        if longest <= maxLongestSide {
            return (w & ~1, h & ~1)
        }
        let ratio = Double(maxLongestSide) / Double(longest)
        let scaledW = max(64, Int((Double(w) * ratio).rounded()) & ~1)
        let scaledH = max(64, Int((Double(h) * ratio).rounded()) & ~1)
        return (scaledW, scaledH)
    }
}

extension PublicScreenCaptureSource: SCStreamOutput, SCStreamDelegate {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard CMSampleBufferIsValid(sampleBuffer) else { return }

        switch type {
        case .screen:
            if let info = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                            as? [[SCStreamFrameInfo: Any]])?.first,
               let status = info[.status] as? Int, Self.isStopStatus(status) {
                stateLock.withLock {
                    guard self.stream === stream else { return }
                    interruption.stoppedFrame()
                    lastPixelBuffer = nil
                }
                return
            }
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            let nowNanos = DispatchTime.now().uptimeNanoseconds
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let (cb, scale, shouldEmit): ((@Sendable (CVPixelBuffer, CMTime, UInt16) -> Void)?, UInt16, Bool) = stateLock.withLock {
                guard self.stream === stream, interruption.error == nil else { return (nil, 0, false) }
                self.lastPixelBuffer = pixelBuffer
                self.lastFramePTS = pts
                let minIntervalNanos = UInt64(900_000_000 / max(15, self.targetFPS))
                if self.lastVideoEmitNanos > 0, nowNanos >= self.lastVideoEmitNanos,
                   (nowNanos - self.lastVideoEmitNanos) < minIntervalNanos {
                    return (nil, 0, false)
                }
                self.lastVideoEmitNanos = nowNanos
                return (self.onVideoFrame, self.currentScalePercent, true)
            }
            guard shouldEmit, let cb else { return }
            cb(pixelBuffer, pts, scale)

        case .audio:
            handleAudioSampleBuffer(sampleBuffer, stream: stream)

        default:
            break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        stateLock.withLock {
            // An explicit revocation still applies if it crossed a rebind within this session.
            guard self.stream === stream || (retiringStream === stream && !Self.canRetry(error)) else { return }
            interruption.didStop(error)
            lastPixelBuffer = nil
        }
    }

    private func handleAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer, stream: SCStream) {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else { return }
        let asbd = asbdPtr.pointee
        let channels = Int(asbd.mChannelsPerFrame)
        guard channels >= 1 else { return }

        var blockBuffer: CMBlockBuffer?
        var bufferListSize = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &bufferListSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard bufferListSize > 0 else { return }

        let rawList = UnsafeMutableRawPointer.allocate(byteCount: bufferListSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawList.deallocate() }
        let ablPtr = rawList.bindMemory(to: AudioBufferList.self, capacity: 1)

        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: bufferListSize,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return }

        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        var interleaved: [Float] = []

        if isNonInterleaved, buffers.count >= 2,
           let leftRaw = buffers[0].mData,
           let rightRaw = buffers[1].mData {
            let frames = Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size
            let left = leftRaw.bindMemory(to: Float.self, capacity: frames)
            let right = rightRaw.bindMemory(to: Float.self, capacity: frames)
            interleaved.reserveCapacity(frames * 2)
            for i in 0..<frames {
                interleaved.append(left[i])
                interleaved.append(right[i])
            }
        } else if let first = buffers.first, let dataPtr = first.mData {
            let count = Int(first.mDataByteSize) / MemoryLayout<Float>.size
            let floats = dataPtr.bindMemory(to: Float.self, capacity: count)
            if channels == 1 {
                interleaved.reserveCapacity(count * 2)
                for i in 0..<count {
                    interleaved.append(floats[i])
                    interleaved.append(floats[i])
                }
            } else {
                interleaved = Array(UnsafeBufferPointer(start: floats, count: count))
            }
        }

        guard !interleaved.isEmpty else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let ptsMicros: UInt64 = pts.isValid && pts.seconds.isFinite && pts.seconds >= 0
            ? UInt64(pts.seconds * 1_000_000)
            : 0

        let chunkSize = AudioToolboxEncoder.framesPerPacket * Int(AudioToolboxEncoder.channels)
        var chunksToEmit: [[Float]] = []

        stateLock.lock()
        guard self.stream === stream, interruption.error == nil else { stateLock.unlock(); return }
        let cb = onAudioPCM
        audioAccumulator.append(contentsOf: interleaved)
        while audioAccumulator.count >= chunkSize {
            chunksToEmit.append(Array(audioAccumulator.prefix(chunkSize)))
            audioAccumulator.removeFirst(chunkSize)
        }
        stateLock.unlock()

        for chunk in chunksToEmit {
            cb?(chunk, ptsMicros)
        }
    }
}
#endif
