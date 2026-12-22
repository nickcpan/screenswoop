// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import CoreMedia
import CoreMediaIO
import CoreVideo
import Foundation
import VideoToolbox

/// The writer always supplies VGA BGRA. Camera apps can independently negotiate
/// a 30 fps source without doubling the workload on the remote device or network.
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
            // Preserve the native 4:3 feed for apps that select VGA.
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
                                       value: kVTScalingMode_Letterbox) == noErr,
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
