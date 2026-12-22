// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import CoreMedia
import CoreMediaIO
import CoreVideo
import Foundation

@main
struct TestCameraOutput {
    private static func makeFrame(_ value: UInt32) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        precondition(CVPixelBufferCreate(nil, 640, 480, kCVPixelFormatType_32BGRA, attrs, &buffer) == kCVReturnSuccess)
        let image = buffer!
        precondition(CVPixelBufferLockBaseAddress(image, []) == kCVReturnSuccess)
        CVPixelBufferGetBaseAddress(image)!.initializeMemory(as: UInt32.self, repeating: value.littleEndian,
            count: CVPixelBufferGetBytesPerRow(image) * 480 / MemoryLayout<UInt32>.size)
        CVPixelBufferUnlockBaseAddress(image, [])
        return image
    }

    private static func brightness(_ image: CVPixelBuffer, x: Int) -> UInt8 {
        precondition(CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let y = CVPixelBufferGetHeight(image) / 2
        if CVPixelBufferIsPlanar(image) {
            let plane = CVPixelBufferGetBaseAddressOfPlane(image, 0)!.assumingMemoryBound(to: UInt8.self)
            return plane[y * CVPixelBufferGetBytesPerRowOfPlane(image, 0) + x]
        }
        let base = CVPixelBufferGetBaseAddress(image)!.assumingMemoryBound(to: UInt8.self)
        let offset = CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA ? x * 4 : x * 2 + 1
        return base[y * CVPixelBufferGetBytesPerRow(image) + offset]
    }

    static func main() throws {
        let black = makeFrame(0xff000000)
        let white = makeFrame(0xffffffff)
        let outputs = try CameraOutput.formats(black: black)
        precondition(outputs.map { CVPixelBufferGetPixelFormatType($0.blank) } == [
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr8, kCVPixelFormatType_32BGRA
        ])
        for output in outputs {
            let duration = CMTime(value: 1, timescale: 30)
            precondition(output.format.minFrameDuration == duration && output.format.maxFrameDuration == duration)
            let sample = output.image(for: white)
            let width = CVPixelBufferGetWidth(sample)
            precondition(CVPixelBufferGetIOSurface(sample) != nil)
            precondition(CMVideoFormatDescriptionMatchesImageBuffer(output.format.formatDescription, imageBuffer: sample))
            precondition(brightness(sample, x: width/2) > 210)
            if width == 1280 {
                precondition(CVPixelBufferGetHeight(sample) == 720 && brightness(sample, x: 24) < 28)
            } else {
                precondition(width == 640 && CVPixelBufferGetHeight(sample) == 480)
            }
            precondition(output.image(for: white) === sample)
            output.invalidate()
            precondition(brightness(output.image(for: black), x: width/2) < 28)
            output.invalidate()
            precondition(brightness(output.image(for: white), x: width/2) > 210)
            precondition(brightness(output.image(for: nil), x: width/2) < 28)
        }
        print("Camera output passed 30 fps format, letterboxing, frame refresh and privacy checks.")
    }
}
