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
        precondition(CVPixelBufferCreate(nil, 1280, 720, kCVPixelFormatType_32BGRA, attrs, &buffer) == kCVReturnSuccess)
        let image = buffer!
        precondition(CVPixelBufferLockBaseAddress(image, []) == kCVReturnSuccess)
        CVPixelBufferGetBaseAddress(image)!.initializeMemory(as: UInt32.self, repeating: value.littleEndian,
            count: CVPixelBufferGetBytesPerRow(image) * 720 / MemoryLayout<UInt32>.size)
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
        let start = CMTime(value: 10, timescale: 1)
        let sent = start + CameraOutput.duration
        let delayed = sent + CMTime(value: 1, timescale: 2)
        precondition(CameraFrameTiming.accepts(sent, since: start, at: sent + CameraOutput.duration))
        precondition(!CameraFrameTiming.accepts(sent, since: start, at: delayed))
        precondition(!CameraFrameTiming.accepts(sent, since: sent + CameraOutput.duration, at: sent + CameraOutput.duration))
        precondition(!CameraFrameTiming.accepts(sent, since: start, at: start))
        precondition(!CameraFrameTiming.accepts(.invalid, since: start, at: sent))
        precondition(CameraFrameTiming.canRepeat(sent, at: delayed))
        precondition(CameraFrameTiming.canRepeat(sent, at: sent + CMTime(value: 11, timescale: 10)))
        precondition(!CameraFrameTiming.canRepeat(sent, at: sent + CMTime(value: 13, timescale: 10)))
        precondition(!CameraFrameTiming.canRepeat(sent, at: start))
        precondition(!CameraFrameTiming.canRepeat(.invalid, at: sent))

        let black = makeFrame(0xff000000)
        let white = makeFrame(0xffffffff)
        let decoded = makeFrame(0xffffffff)
        CVBufferSetAttachment(decoded, kCVImageBufferColorPrimariesKey,
                              kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(decoded, kCVImageBufferTransferFunctionKey,
                              kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(decoded, kCVImageBufferFieldCountKey, 1 as CFNumber, .shouldPropagate)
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
            precondition(width == 1280 && CVPixelBufferGetHeight(sample) == 720)
            precondition(brightness(sample, x: 24) > 210)
            precondition(output.image(for: white) === sample)
            output.invalidate()
            precondition(brightness(output.image(for: black), x: width/2) < 28)
            output.invalidate()
            precondition(brightness(output.image(for: white), x: width/2) > 210)
            precondition(brightness(output.image(for: nil), x: width/2) < 28)

            // Exercise the same sample construction as the live CMIO source.
            // Checking only the converted pixel values misses rejected samples.
            let now = CMClockGetHostTimeClock().time
            let live = try output.sample(for: decoded, at: now)
            let image = live.imageBuffer!
            precondition(live.presentationTimeStamp == now && live.duration == duration)
            precondition(CMVideoFormatDescriptionMatchesImageBuffer(live.formatDescription!, imageBuffer: image))
            precondition(CVPixelBufferGetPixelFormatType(image) == CVPixelBufferGetPixelFormatType(output.blank))
            precondition(brightness(image, x: width / 2) > 210)
            let idle = try output.sample(for: nil, at: now + duration)
            precondition(brightness(idle.imageBuffer!, x: width / 2) < 28)
        }
        print("Camera output passed 720p30 format, full-width output, jitter, expiry and privacy checks.")
    }
}
