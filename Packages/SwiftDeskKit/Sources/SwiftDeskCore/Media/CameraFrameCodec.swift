// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import CoreImage
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Independent JPEG frames let either endpoint discard stale frames under backpressure.
package final class CameraFrameCodec {
    package static let width = 640
    package static let height = 480
    package static let frameIntervalNanos: UInt64 = 1_000_000_000 / 15 + 1
    package static let maxJPEGBytes = 64 * 1024
    package static let maxPacketBytes = 8 + maxJPEGBytes
    private static let bounds = CGRect(x: 0, y: 0, width: width, height: height)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    package init() {}

    /// Scales uniformly to fill the 4:3 output and center-crops any excess.
    package func encode(_ image: CIImage) throws -> Data? {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0, !extent.isInfinite else { throw invalidFrame }
        let scale = max(Self.bounds.width / extent.width, Self.bounds.height / extent.height)
        let frame = image.transformed(by: CGAffineTransform(
            a: scale, b: 0, c: 0, d: scale,
            tx: (Self.bounds.width - extent.width * scale) / 2 - extent.minX * scale,
            ty: (Self.bounds.height - extent.height * scale) / 2 - extent.minY * scale
        )).cropped(to: Self.bounds)
        let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        for level in [0.58, 0.32, 0.20] {
            guard let jpeg = context.jpegRepresentation(of: frame, colorSpace: colorSpace, options: [quality: level]) else {
                throw invalidFrame
            }
            if jpeg.count <= Self.maxJPEGBytes { return jpeg }
        }
        // Fine noise can still exceed the hard byte budget. Soften those
        // frames while retaining the negotiated output dimensions.
        let softened = frame.clampedToExtent().applyingGaussianBlur(sigma: 1).cropped(to: Self.bounds)
        guard let jpeg = context.jpegRepresentation(of: softened, colorSpace: colorSpace, options: [quality: 0.20]) else {
            throw invalidFrame
        }
        return jpeg.count <= Self.maxJPEGBytes ? jpeg : nil
    }

    package func decode(_ jpeg: Data) throws -> CVPixelBuffer {
        guard !jpeg.isEmpty, jpeg.count <= Self.maxJPEGBytes,
              let source = CGImageSourceCreateWithData(jpeg as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
              CGImageSourceGetCount(source) == 1,
              CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              properties[kCGImagePropertyPixelWidth] as? Int == Self.width,
              properties[kCGImagePropertyPixelHeight] as? Int == Self.height,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width == Self.width, image.height == Self.height
        else { throw invalidFrame }

        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        guard CVPixelBufferCreate(nil, Self.width, Self.height, kCVPixelFormatType_32BGRA, attributes, &buffer)
                == kCVReturnSuccess, let buffer
        else { throw invalidFrame }
        context.render(CIImage(cgImage: image), to: buffer, bounds: Self.bounds, colorSpace: colorSpace)
        return buffer
    }

    private var invalidFrame: WireProtocolError {
        .malformedPayload("Camera requires a 640 × 480 JPEG frame.")
    }
}
