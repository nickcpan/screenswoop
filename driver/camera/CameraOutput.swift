// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import CoreMedia
import CoreMediaIO
import CoreVideo
import Foundation
import VideoToolbox

/// Publish the native 720p30 feed in the pixel format negotiated by each reader.
final class CameraOutput {
    static let duration = CMTime(value: 1, timescale: 30)
    let format: CMIOExtensionStreamFormat
    let blank: CVPixelBuffer
    private let pool: CVPixelBufferPool?
    private let transfer: VTPixelTransferSession?
    private var cached: CVPixelBuffer?

    static func formats(black: CVPixelBuffer) throws -> [CameraOutput] {
        try [
            CameraOutput(black: black, subtype: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
            CameraOutput(black: black, subtype: kCVPixelFormatType_422YpCbCr8),
            CameraOutput(black: black, subtype: kCVPixelFormatType_32BGRA)
        ]
    }

    private init(black: CVPixelBuffer, subtype: OSType) throws {
        if subtype == kCVPixelFormatType_32BGRA {
            pool = nil
            transfer = nil
            blank = black
        } else {
            let attributes: [CFString: Any] = [
                kCVPixelBufferWidthKey: 1280, kCVPixelBufferHeightKey: 720,
                kCVPixelBufferPixelFormatTypeKey: subtype, kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
            ]
            var buffers: CVPixelBufferPool?
            var session: VTPixelTransferSession?
            guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &buffers) == kCVReturnSuccess,
                  let buffers,
                  VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session) == noErr,
                  let session,
                  VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_ScalingMode,
                                       value: kVTScalingMode_Normal) == noErr,
                  let fallback = Self.convert(black, pool: buffers, transfer: session) else {
                throw CameraExtensionError.invalidFormat
            }
            pool = buffers
            transfer = session
            blank = fallback
        }
        var description: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: blank,
                                                            formatDescriptionOut: &description) == noErr,
              let description else { throw CameraExtensionError.invalidFormat }
        format = CMIOExtensionStreamFormat(formatDescription: description, maxFrameDuration: Self.duration,
                                           minFrameDuration: Self.duration, validFrameDurations: nil)
    }

    // Called only from the provider queue. Never retain a prior frame after stop or expiry.
    func invalidate() { cached = nil }

    func image(for input: CVPixelBuffer?) -> CVPixelBuffer {
        guard let input else { invalidate(); return blank }
        guard let pool, let transfer else { return input }
        if let cached { return cached }
        cached = Self.convert(input, pool: pool, transfer: transfer)
        return cached ?? blank
    }

    func sample(for input: CVPixelBuffer?, at time: CMTime) throws -> CMSampleBuffer {
        let image = image(for: input)
        // H.264 decoding adds color and field attachments. Pixel transfer can
        // propagate these to YUV too. The blank frame's description then
        // fails CoreMedia's image-buffer check, even at the same size and FourCC.
        let description = image === blank ? format.formatDescription :
            try CMVideoFormatDescription(imageBuffer: image)
        return try CMSampleBuffer(imageBuffer: image, formatDescription: description,
            sampleTiming: CMSampleTimingInfo(duration: Self.duration, presentationTimeStamp: time,
                                             decodeTimeStamp: .invalid))
    }

    private static func convert(_ input: CVPixelBuffer, pool: CVPixelBufferPool,
                                transfer: VTPixelTransferSession) -> CVPixelBuffer? {
        let limit = [kCVPixelBufferPoolAllocationThresholdKey: 8] as CFDictionary
        var output: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limit, &output) == kCVReturnSuccess,
              let output,
              VTPixelTransferSessionTransferImage(transfer, from: input, to: output) == noErr else { return nil }
        return output
    }
}
