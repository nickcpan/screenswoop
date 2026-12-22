// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

#if os(macOS)
import CoreMedia
import CoreMediaIO
import CoreVideo
import Foundation
import SwiftDeskCore
import SwiftDeskHostCore

/// Owns the write-only CoreMediaIO stream of the installed ScreenSwoop Camera extension.
public final class VirtualCamera: HostCameraSink, @unchecked Sendable {
    private static let lease = NSLock()
    private static var occupied = false
    private static let duration = CMTime(value: 1, timescale: CameraFrameCodec.fps)

    private let lock = NSLock()
    private let device: CMIODeviceID
    private let stream: CMIOStreamID
    private var queue: CMSimpleQueue?
    private var queueFullSince: CMTime?

    public static let devicesDidChange = Notification.Name("ScreenSwoop.CMIODevicesDidChange")
    public static var isAvailable: Bool { VirtualCameraDevice.findSink() != nil }

    public init() throws {
        guard let (device, stream) = VirtualCameraDevice.findSink() else { throw CameraRedirectionError.unavailable }
        self.device = device
        self.stream = stream
        try Self.lease.withLock {
            guard !Self.occupied else { throw CameraRedirectionError.busy }
            var storage: Unmanaged<CMSimpleQueue>?
            // Passing nil unregisters a callback and can succeed without returning a queue.
            // We poll capacity before enqueueing and need no work on the CMIO callback thread.
            let copyStatus = CMIOStreamCopyBufferQueue(stream, { _, _, _ in }, nil, &storage)
            let buffers = storage?.takeRetainedValue()
            guard copyStatus == noErr, let buffers else { throw CameraRedirectionError.unavailable }

            let startStatus = CMIODeviceStartStream(device, stream)
            if startStatus == kCMIOHardwareNotStoppedError { throw CameraRedirectionError.busy }
            guard startStatus == noErr else { throw CameraRedirectionError.unavailable }
            queue = buffers
            Self.occupied = true
        }
    }

    public func write(_ buffer: CVPixelBuffer) throws {
        try lock.withLock {
            guard let queue, CVPixelBufferGetWidth(buffer) == CameraFrameCodec.width,
                  CVPixelBufferGetHeight(buffer) == CameraFrameCodec.height,
                  CVPixelBufferGetIOSurface(buffer) != nil,
                  CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else {
                throw CameraRedirectionError.unavailable
            }

            // Drop incoming frames under back pressure rather than blocking the session.
            let timestamp = CMClockGetHostTimeClock().time
            if CMSimpleQueueGetCount(queue) >= CMSimpleQueueGetCapacity(queue) {
                let firstFull = queueFullSince ?? timestamp
                queueFullSince = firstFull
                if CMTimeCompare(timestamp - firstFull, CMTime(value: 1, timescale: 1)) >= 0 {
                    throw CameraRedirectionError.unavailable
                }
                return
            }
            queueFullSince = nil

            var format: CMVideoFormatDescription?
            guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer,
                                                                formatDescriptionOut: &format) == noErr,
                  let format else { throw CameraRedirectionError.unavailable }
            var timing = CMSampleTimingInfo(duration: Self.duration, presentationTimeStamp: timestamp,
                                            decodeTimeStamp: .invalid)
            var sample: CMSampleBuffer?
            guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer,
                formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
                let sample else { throw CameraRedirectionError.unavailable }

            // CoreMediaIO takes ownership when it dequeues an output sample.
            let retained = Unmanaged.passRetained(sample)
            let status = CMSimpleQueueEnqueue(queue, element: retained.toOpaque())
            if status != noErr { retained.release() }
            guard status == noErr || status == kCMSimpleQueueError_QueueIsFull else {
                throw CameraRedirectionError.unavailable
            }
        }
    }

    /// Reports whether a local app has started reading the extension's source stream.
    public func hasReaders() throws -> Bool {
        try lock.withLock {
            guard queue != nil else { throw CameraRedirectionError.unavailable }
            return try VirtualCameraDevice.hasReaders(device)
        }
    }

    public func close() {
        lock.withLock {
            guard queue != nil else { return }
            Self.lease.withLock {
                CMIODeviceStopStream(device, stream)
                queue = nil
                Self.occupied = false
            }
        }
    }

    deinit { close() }
}
#endif
