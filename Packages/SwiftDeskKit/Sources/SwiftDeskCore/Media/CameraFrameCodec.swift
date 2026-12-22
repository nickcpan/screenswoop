// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

package enum CameraFrameCodec {
    package static let width = 1280
    package static let height = 720
    package static let fps: Int32 = 30
    package static let maxPacketBytes = 256 * 1024
    static let duration = CMTime(value: 1, timescale: fps)

    static func accepts(_ packet: VideoPacket) -> Bool {
        guard packet.codec == .h264, packet.width == width, packet.height == height,
              packet.scaleFactorPercent == 100, packet.presentationTimeMicros <= UInt64(Int64.max),
              !packet.payload.isEmpty else { return false }
        guard packet.isKeyframe else { return packet.parameterSets.isEmpty }
        guard packet.parameterSets.count <= 4096, let sets = try? HardwareVideoDecoder.unpackParameterSets(packet.parameterSets),
              sets.count == 2,
              let sps = sets[0].first, sps & 0x1f == 7,
              let pps = sets[1].first, pps & 0x1f == 8 else { return false }
        return true
    }
}

/// One serial caller owns the session. Coalescing happens on raw frames before
/// this encoder so transport backpressure cannot discard a prediction reference.
package final class CameraVideoEncoder {
    private let session: VTCompressionSession
    private var pool: CVPixelBufferPool?
    private var transfer: VTPixelTransferSession?
    private var frameIndex: UInt64 = 0
    private var needsKeyframe = true
    private var lastKeyframeTime: CMTime?

    package init() throws {
        var specification: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true
        ]
        if #available(iOS 17.4, *) {
            specification[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder] = true
        }
        // Some Intel Macs can encode H.264 without supporting Apple's
        // low-latency rate controller. Keep real-time, no B frames and the same
        // output limits when using the regular VideoToolbox encoder there.
        do {
            session = try Self.createSession(specification)
        } catch {
            #if os(macOS) && arch(x86_64)
            session = try Self.createSession([kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true])
            #else
            throw error
            #endif
        }

        try set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        try set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        try set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel)
        try set(kVTCompressionPropertyKey_ExpectedFrameRate, CameraFrameCodec.fps as CFNumber)
        try set(kVTCompressionPropertyKey_AverageBitRate, 2_000_000 as CFNumber)
        let prepared = VTCompressionSessionPrepareToEncodeFrames(session)
        guard prepared == noErr else { throw VideoCodecError.sessionCreationFailed(prepared) }
    }

    private static func createSession(_ specification: [CFString: Any]) throws -> VTCompressionSession {
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(CameraFrameCodec.width), height: Int32(CameraFrameCodec.height),
            codecType: kCMVideoCodecType_H264, encoderSpecification: specification as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil,
            refcon: nil, compressionSessionOut: &created
        )
        guard status == noErr, let created else { throw VideoCodecError.sessionCreationFailed(status) }
        return created
    }

    deinit { VTCompressionSessionInvalidate(session) }

    private func set(_ key: CFString, _ value: CFTypeRef) throws {
        let status = VTSessionSetProperty(session, key: key, value: value)
        guard status == noErr else { throw VideoCodecError.sessionCreationFailed(status) }
    }

    package func encode(_ image: CVPixelBuffer, at time: CMTime, discontinuity: Bool = false) throws -> VideoPacket? {
        let input = try fit(image)
        // Low-latency mode uses an indefinite GOP. Force recovery points from
        // capture timestamps so backpressure cannot extend the GOP in time.
        let recoveryDue = lastKeyframeTime.map {
            CMTimeCompare(time - $0, CMTime(value: 1, timescale: 1)) >= 0
        } ?? true
        let forceKeyframe = needsKeyframe || discontinuity || recoveryDue
        let properties = forceKeyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue!] as CFDictionary : nil
        let index = frameIndex
        frameIndex += 1
        let reply = EncodeReply()
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: input, presentationTimeStamp: time, duration: CameraFrameCodec.duration,
            frameProperties: properties, infoFlagsOut: nil
        ) { status, _, sample in
            reply.set(status, sample)
        }
        guard status == noErr else { throw VideoCodecError.encodingFailed(status) }
        let finished = VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: time)
        guard finished == noErr else { throw VideoCodecError.encodingFailed(finished) }

        let (result, sample) = reply.take()
        guard result == noErr else { throw VideoCodecError.encodingFailed(result) }
        let config = HardwareVideoEncoder.Configuration(
            codec: .h264, width: CameraFrameCodec.width, height: CameraFrameCodec.height,
            scaleFactorPercent: 100, fps: Int(CameraFrameCodec.fps), bitrateBps: 2_000_000
        )
        guard let sample, let packet = HardwareVideoEncoder.extractPacket(from: sample, config: config, frameIndex: index),
              !forceKeyframe || packet.isKeyframe, CameraFrameCodec.accepts(packet),
              8 + VideoPacket.headerSize + packet.parameterSets.count + packet.payload.count <= CameraFrameCodec.maxPacketBytes else {
            needsKeyframe = true
            return nil
        }
        needsKeyframe = false
        if packet.isKeyframe { lastKeyframeTime = time }
        return packet
    }

    private func fit(_ image: CVPixelBuffer) throws -> CVPixelBuffer {
        let format = CVPixelBufferGetPixelFormatType(image)
        let acceptsDirectInput = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
            format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || format == kCVPixelFormatType_32BGRA
        if acceptsDirectInput, CVPixelBufferGetWidth(image) == CameraFrameCodec.width,
           CVPixelBufferGetHeight(image) == CameraFrameCodec.height { return image }
        if pool == nil {
            let attributes: [CFString: Any] = [
                kCVPixelBufferWidthKey: CameraFrameCodec.width,
                kCVPixelBufferHeightKey: CameraFrameCodec.height,
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
            ]
            var buffers: CVPixelBufferPool?
            var transferSession: VTPixelTransferSession?
            guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &buffers) == kCVReturnSuccess,
                  let buffers,
                  VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transferSession) == noErr,
                  let transferSession,
                  VTSessionSetProperty(transferSession, key: kVTPixelTransferPropertyKey_ScalingMode,
                                       value: kVTScalingMode_Letterbox) == noErr else {
                throw VideoCodecError.encodingFailed(kVTParameterErr)
            }
            pool = buffers
            transfer = transferSession
        }
        guard let pool, let transfer else { throw VideoCodecError.encodingFailed(kVTParameterErr) }
        let limit = [kCVPixelBufferPoolAllocationThresholdKey: 3] as CFDictionary
        var result: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limit, &result) == kCVReturnSuccess,
              let result, VTPixelTransferSessionTransferImage(transfer, from: image, to: result) == noErr else {
            throw VideoCodecError.encodingFailed(kVTParameterErr)
        }
        return result
    }

    private final class EncodeReply: @unchecked Sendable {
        private let lock = NSLock()
        private var result: (OSStatus, CMSampleBuffer?) = (noErr, nil)

        func set(_ status: OSStatus, _ sample: CMSampleBuffer?) {
            lock.withLock { result = (status, sample) }
        }

        func take() -> (OSStatus, CMSampleBuffer?) { lock.withLock { result } }
    }
}

/// A decoder belongs to one reader interval. A gap or decode failure retires
/// its prediction state until a self-contained keyframe arrives.
package final class CameraVideoDecoder {
    private let decoder = HardwareVideoDecoder { _ in }
    private var lastIndex: UInt64?
    private var hasReference = false

    package init() {}

    package func decode(_ packet: VideoPacket) -> CVPixelBuffer? {
        if let lastIndex {
            guard packet.frameIndex > lastIndex else { return nil }
            if packet.frameIndex != lastIndex + 1 { reset() }
        }
        lastIndex = packet.frameIndex
        guard packet.isKeyframe || hasReference else { return nil }
        do {
            guard let frame = try decoder.decodeCamera(packet) else {
                reset()
                return nil
            }
            hasReference = true
            return frame
        } catch {
            reset()
            return nil
        }
    }

    private func reset() {
        hasReference = false
        decoder.invalidate()
    }
}
