// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Decoded video frame backed by a zero-copy `IOSurface` `CVPixelBuffer` ready for Metal rendering.
public struct DecodedVideoFrame: @unchecked Sendable {
    public let pixelBuffer: CVPixelBuffer
    public let width: Int
    public let height: Int
    public let scaleFactorPercent: UInt16
    public let frameIndex: UInt64
    public let presentationTimeMicros: UInt64
}

/// Hardware-accelerated HEVC / H.264 video decoder powered by Apple `VideoToolbox`.
/// Runs identically on macOS 14+ and iOS 17+, outputting Metal-compatible `CVPixelBuffer` frames.
public final class HardwareVideoDecoder: @unchecked Sendable {
    private let lock = NSLock()
    private var session: VTDecompressionSession?
    private var formatDescription: CMVideoFormatDescription?
    private var currentCodec: VideoCodecKind?
    private var currentParameterSets = Data()
    private let onFrame: @Sendable (DecodedVideoFrame) -> Void

    public init(onFrame: @escaping @Sendable (DecodedVideoFrame) -> Void) {
        self.onFrame = onFrame
    }

    deinit {
        invalidate()
    }

    public func invalidate() {
        lock.lock()
        let current = session
        session = nil
        formatDescription = nil
        currentParameterSets = Data()
        lock.unlock()
        if let current {
            VTDecompressionSessionInvalidate(current)
        }
    }

    public func decode(_ packet: VideoPacket) throws {
        let (activeSession, activeFormat) = try session(for: packet)
        let sample = try Self.makeSample(packet, format: activeFormat)
        let callback = onFrame
        let decodeStatus = VTDecompressionSessionDecodeFrame(
            activeSession, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression], infoFlagsOut: nil
        ) { status, _, imageBuffer, _, _ in
            guard status == noErr, let imageBuffer else { return }
            callback(DecodedVideoFrame(
                pixelBuffer: imageBuffer,
                width: CVPixelBufferGetWidth(imageBuffer),
                height: CVPixelBufferGetHeight(imageBuffer),
                scaleFactorPercent: packet.scaleFactorPercent,
                frameIndex: packet.frameIndex,
                presentationTimeMicros: packet.presentationTimeMicros
            ))
        }
        guard decodeStatus == noErr else { throw VideoCodecError.decodingFailed(decodeStatus) }
    }

    func decodeCamera(_ packet: VideoPacket) throws -> CVPixelBuffer? {
        let dimensions = CMVideoDimensions(width: Int32(CameraFrameCodec.width), height: Int32(CameraFrameCodec.height))
        let (activeSession, activeFormat) = try session(for: packet, dimensions: dimensions)
        let sample = try Self.makeSample(packet, format: activeFormat)
        var result: CVPixelBuffer?
        var resultStatus: OSStatus = noErr
        // Omitting asynchronous decompression and temporal processing makes
        // VideoToolbox invoke this callback before returning on the same thread.
        let decodeStatus = VTDecompressionSessionDecodeFrame(
            activeSession, sampleBuffer: sample, flags: [], infoFlagsOut: nil
        ) { status, _, imageBuffer, _, _ in
            resultStatus = status
            result = imageBuffer
        }
        guard decodeStatus == noErr else { throw VideoCodecError.decodingFailed(decodeStatus) }
        guard resultStatus == noErr else { throw VideoCodecError.decodingFailed(resultStatus) }
        return result
    }

    private func session(
        for packet: VideoPacket, dimensions: CMVideoDimensions? = nil
    ) throws -> (VTDecompressionSession, CMVideoFormatDescription) {
        try lock.withLock {
            if !packet.parameterSets.isEmpty &&
                (packet.parameterSets != currentParameterSets || currentCodec != packet.codec || session == nil) {
                try configureSessionLocked(codec: packet.codec, parameterSetsBlob: packet.parameterSets,
                                           dimensions: dimensions)
            }
            guard let session, let formatDescription else { throw VideoCodecError.missingParameterSets }
            return (session, formatDescription)
        }
    }

    private static func makeSample(_ packet: VideoPacket, format: CMVideoFormatDescription) throws -> CMSampleBuffer {
        // Create CMBlockBuffer copying packet payload cleanly for async VideoToolbox decode.
        var blockBuffer: CMBlockBuffer?
        let payloadCount = packet.payload.count
        guard payloadCount > 0, packet.presentationTimeMicros <= UInt64(Int64.max) else {
            throw VideoCodecError.decodingFailed(kVTParameterErr)
        }

        let allocStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: payloadCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: payloadCount,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard allocStatus == kCMBlockBufferNoErr, let blockBuffer else {
            throw VideoCodecError.decodingFailed(allocStatus)
        }

        let replaceStatus = packet.payload.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: payloadCount
            )
        }
        guard replaceStatus == kCMBlockBufferNoErr else {
            throw VideoCodecError.decodingFailed(replaceStatus)
        }

        var sampleBuffer: CMSampleBuffer?
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: CMTimeValue(packet.presentationTimeMicros), timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var sampleSize = payloadCount
        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sampleBuffer else {
            throw VideoCodecError.decodingFailed(sbStatus)
        }

        return sampleBuffer
    }

    public func waitForAsynchronousFrames() {
        lock.lock()
        let current = session
        lock.unlock()
        if let current {
            VTDecompressionSessionWaitForAsynchronousFrames(current)
        }
    }

    // MARK: - Private

    private func configureSessionLocked(
        codec: VideoCodecKind, parameterSetsBlob: Data, dimensions: CMVideoDimensions?
    ) throws {
        let sets = try Self.unpackParameterSets(parameterSetsBlob)
        guard !sets.isEmpty else { throw VideoCodecError.invalidParameterSets }

        var newFormat: CMVideoFormatDescription?
        let status: OSStatus = withUnsafeParameterSetPointers(sets) { pointers, sizes in
            if codec == .hevc {
                return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: pointers.count,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    extensions: nil,
                    formatDescriptionOut: &newFormat
                )
            } else {
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: pointers.count,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &newFormat
                )
            }
        }
        guard status == noErr, let newFormat else {
            throw VideoCodecError.formatDescriptionFailed(status)
        }

        if let dimensions {
            let actual = CMVideoFormatDescriptionGetDimensions(newFormat)
            guard actual.width == dimensions.width, actual.height == dimensions.height else {
                throw VideoCodecError.invalidParameterSets
            }
        }

        let destAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey: kCFBooleanTrue!,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]

        var newSession: VTDecompressionSession?
        let createStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: newFormat,
            decoderSpecification: nil,
            imageBufferAttributes: destAttrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &newSession
        )
        guard createStatus == noErr, let newSession else {
            throw VideoCodecError.sessionCreationFailed(createStatus)
        }
        VTSessionSetProperty(newSession, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)

        if let old = session {
            VTDecompressionSessionInvalidate(old)
        }
        session = newSession
        formatDescription = newFormat
        currentCodec = codec
        currentParameterSets = parameterSetsBlob
    }

    static func unpackParameterSets(_ blob: Data) throws -> [Data] {
        guard !blob.isEmpty else { throw VideoCodecError.invalidParameterSets }
        var offset = blob.startIndex
        let count = Int(blob[offset])
        offset += 1
        var result: [Data] = []
        result.reserveCapacity(count)
        for _ in 0..<count {
            guard offset + 2 <= blob.endIndex else { throw VideoCodecError.invalidParameterSets }
            let hi = UInt16(blob[offset])
            let lo = UInt16(blob[offset + 1])
            let len = Int((hi << 8) | lo)
            offset += 2
            guard len > 0, offset + len <= blob.endIndex else { throw VideoCodecError.invalidParameterSets }
            result.append(Data(blob[offset..<(offset + len)]))
            offset += len
        }
        guard offset == blob.endIndex else { throw VideoCodecError.invalidParameterSets }
        return result
    }

    private func withUnsafeParameterSetPointers<R>(
        _ sets: [Data],
        body: ([UnsafePointer<UInt8>], [Int]) -> R
    ) -> R {
        func recurse(
            index: Int,
            pointers: inout [UnsafePointer<UInt8>],
            sizes: inout [Int]
        ) -> R {
            if index == sets.count {
                return body(pointers, sizes)
            }
            return sets[index].withUnsafeBytes { raw in
                let base = raw.bindMemory(to: UInt8.self).baseAddress!
                pointers.append(base)
                sizes.append(sets[index].count)
                return recurse(index: index + 1, pointers: &pointers, sizes: &sizes)
            }
        }
        var pointers: [UnsafePointer<UInt8>] = []
        var sizes: [Int] = []
        pointers.reserveCapacity(sets.count)
        sizes.reserveCapacity(sets.count)
        return recurse(index: 0, pointers: &pointers, sizes: &sizes)
    }
}
