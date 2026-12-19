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

    var currentCaptureMetrics: (width: Int, height: Int, scaleFactor: Double) {
        stateLock.withLock {
            (currentCaptureWidth, currentCaptureHeight, Double(currentScalePercent) / 100.0)
        }
    }

    func start(
        displayID: UInt32?,
        targetFPS: Int,
        audioEnabled: Bool,
        onVideoFrame: @escaping @Sendable (CVPixelBuffer, CMTime, UInt16) -> Void,
        onAudioPCM: @escaping @Sendable ([Float], UInt64) -> Void
    ) async throws {
        guard Self.hasScreenRecordingPermission() else {
            throw ScreenCaptureError.permissionDenied
        }
        await stop()

        stateLock.withLock {
            self.targetFPS = max(15, min(targetFPS, 120))
            self.lastVideoEmitNanos = 0
            self.audioEnabled = audioEnabled
            self.onVideoFrame = onVideoFrame
            self.onAudioPCM = onAudioPCM
            self.audioAccumulator.removeAll(keepingCapacity: true)
        }

        try await startCaptureStream(displayID: displayID)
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
        let snapshot = stateLock.withLock { () -> (CVPixelBuffer?, CMTime, UInt16, (@Sendable (CVPixelBuffer, CMTime, UInt16) -> Void)?) in
            (lastPixelBuffer, lastFramePTS, currentScalePercent, onVideoFrame)
        }
        guard let pb = snapshot.0, let cb = snapshot.3 else { return }
        videoQueue.async {
            let bumpedPTS = CMTimeAdd(snapshot.1, CMTime(value: 1, timescale: 1000))
            cb(pb, bumpedPTS, snapshot.2)
        }
    }

    func stop() async {
        let (active, assertion) = stateLock.withLock { () -> (SCStream?, IOPMAssertionID) in
            let s = stream
            let a = sleepAssertionID
            stream = nil
            currentDisplayID = nil
            lastPixelBuffer = nil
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
    func startCaptureStream(displayID: UInt32?, waitForRequestedDisplay: Bool = false) async throws {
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
        if waitForRequestedDisplay, let requested = displayID,
           !content.displays.contains(where: { $0.displayID == requested }) {
            for _ in 0..<15 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                if let refreshed = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) {
                    content = refreshed
                    if refreshed.displays.contains(where: { $0.displayID == requested }) {
                        break
                    }
                }
            }
        }

        let selected: SCDisplay
        if let requested = displayID, let match = content.displays.first(where: { $0.displayID == requested }) {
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
            width: mode?.pixelWidth ?? selected.width,
            height: mode?.pixelHeight ?? selected.height
        )
        let scale = selected.width > 0 ? Double(pixelW) / Double(selected.width) : 2.0

        let (fps, wantAudio, existing) = stateLock.withLock { (targetFPS, audioEnabled, stream) }
        func commitSelection() {
            stateLock.withLock {
                self.lastPixelBuffer = nil
                self.lastVideoEmitNanos = 0
                self.currentDisplayID = selected.displayID
                self.currentCaptureWidth = pixelW
                self.currentCaptureHeight = pixelH
                self.currentScalePercent = UInt16((max(1.0, scale) * 100.0).rounded())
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
            try await existing.updateContentFilter(filter)
            try await existing.updateConfiguration(config)
            commitSelection()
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
        try await newStream.startCapture()
        stateLock.withLock { self.stream = newStream }
        commitSelection()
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
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            let nowNanos = DispatchTime.now().uptimeNanoseconds
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let (cb, scale, shouldEmit): ((@Sendable (CVPixelBuffer, CMTime, UInt16) -> Void)?, UInt16, Bool) = stateLock.withLock {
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
            handleAudioSampleBuffer(sampleBuffer)

        default:
            break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        // Session layer observes stream lifecycle through frame watchdog or explicit stop.
    }

    private func handleAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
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
