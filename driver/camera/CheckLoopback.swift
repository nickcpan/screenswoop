// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import AVFoundation
import CoreMedia
import CoreMediaIO
import CoreVideo
import Foundation
import SwiftDeskHostFull

private struct ProbeError: LocalizedError {
    let message: String
    var errorDescription: String? { message }

    init(_ message: String) { self.message = message }
}

private func address(_ selector: Int, scope: Int = kCMIOObjectPropertyScopeGlobal) -> CMIOObjectPropertyAddress {
    CMIOObjectPropertyAddress(mSelector: UInt32(selector), mScope: UInt32(scope),
                              mElement: UInt32(kCMIOObjectPropertyElementMain))
}

private func objectIDs(_ object: CMIOObjectID, _ property: CMIOObjectPropertyAddress) -> [CMIOObjectID] {
    var property = property
    var size: UInt32 = 0
    let stride = UInt32(MemoryLayout<CMIOObjectID>.stride)
    guard CMIOObjectGetPropertyDataSize(object, &property, 0, nil, &size) == noErr,
          size > 0, size.isMultiple(of: stride) else { return [] }
    var objects = [CMIOObjectID](repeating: 0, count: Int(size / stride))
    var used: UInt32 = 0
    let status = objects.withUnsafeMutableBytes {
        CMIOObjectGetPropertyData(object, &property, 0, nil, size, &used, $0.baseAddress)
    }
    guard status == noErr, used <= size, used.isMultiple(of: stride) else { return [] }
    return Array(objects.prefix(Int(used / stride)))
}

private func findSource() throws -> (CMIODeviceID, CMIOStreamID) {
    // Match the exact UIDs accepted by SwiftDeskHostFull's VirtualCameraDevice.
    let cameraUIDs = ["xyz.pan1c.remote.camera.device", "2078863D-B2A5-48B1-8B80-5016460C8A94"]
    let system = CMIOObjectID(kCMIOObjectSystemObject)
    for device in objectIDs(system, address(kCMIOHardwarePropertyDevices)) {
        var uidAddress = address(kCMIODevicePropertyDeviceUID)
        var storage: Unmanaged<CFString>?
        var used: UInt32 = 0
        let status = CMIOObjectGetPropertyData(device, &uidAddress, 0, nil,
            UInt32(MemoryLayout.size(ofValue: storage)), &used, &storage)
        guard status == noErr, let storage else { continue }
        let uid = storage.takeRetainedValue() as String
        guard cameraUIDs.contains(where: { uid.caseInsensitiveCompare($0) == .orderedSame }) else { continue }

        let inputs = objectIDs(device, address(kCMIODevicePropertyStreams, scope: kCMIODevicePropertyScopeInput))
        for stream in inputs + objectIDs(device, address(kCMIODevicePropertyStreams)) {
            var directionAddress = address(kCMIOStreamPropertyDirection)
            var direction: UInt32 = 0
            let status = CMIOObjectGetPropertyData(stream, &directionAddress, 0, nil,
                UInt32(MemoryLayout.size(ofValue: direction)), &used, &direction)
            // CMIO calls the extension's source an input stream from the reader's perspective.
            if status == noErr, direction == 1 { return (device, stream) }
        }
        throw ProbeError("ScreenSwoop Camera was found, but its CMIO source stream is missing.")
    }
    throw ProbeError("ScreenSwoop Camera is unavailable. Check Camera Extensions in System Settings.")
}

private func syntheticFrame(magentaOnLeft: Bool) throws -> CVPixelBuffer {
    let width = 640
    let height = 480
    let magenta = UInt32(0xffff00ff).littleEndian
    let cyan = UInt32(0xff00ffff).littleEndian
    var storage: CVPixelBuffer?
    let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
    guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes, &storage) == kCVReturnSuccess,
          let buffer = storage, CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
        throw ProbeError("Could not allocate or lock the synthetic frame.")
    }
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw ProbeError("Synthetic frame has no pixel storage.") }
    let stride = CVPixelBufferGetBytesPerRow(buffer)
    for y in 0..<height {
        let row = base.advanced(by: y * stride)
        row.initializeMemory(as: UInt32.self, repeating: magentaOnLeft ? magenta : cyan, count: width / 2)
        row.advanced(by: width / 2 * MemoryLayout<UInt32>.stride)
            .initializeMemory(as: UInt32.self, repeating: magentaOnLeft ? cyan : magenta, count: width / 2)
    }
    return buffer
}

private enum Pattern: String {
    case black, magentaCyan, cyanMagenta, other
}

private enum Pixel {
    case black, magenta, cyan, other

    init(luma: UInt8, cb: UInt8, cr: UInt8) {
        if luma <= 32, (112...144).contains(cb), (112...144).contains(cr) {
            self = .black
        } else if luma > 48, cr > 158 {
            self = .magenta
        } else if luma > 48, cr < 98 {
            self = .cyan
        } else {
            self = .other
        }
    }

    init(bgra: UnsafePointer<UInt8>) {
        let (blue, green, red) = (Int(bgra[0]), Int(bgra[1]), Int(bgra[2]))
        if max(blue, green, red) <= 24 {
            self = .black
        } else if red - green > 80, blue > 128 {
            self = .magenta
        } else if green - red > 80, blue > 128 {
            self = .cyan
        } else {
            self = .other
        }
    }
}

private func inspect(_ image: CVPixelBuffer) throws -> (Pattern, String) {
    let width = CVPixelBufferGetWidth(image)
    let height = CVPixelBufferGetHeight(image)
    let format = CVPixelBufferGetPixelFormatType(image)
    let fourCC = String(decoding: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: format >> $0) }, as: UTF8.self)
    let description = "\(width)×\(height) \(fourCC)"
    guard CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else {
        throw ProbeError("Could not lock the source frame (\(description)).")
    }
    defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }

    func pixelAt(x: Int, y: Int) throws -> Pixel {
        switch format {
        case kCVPixelFormatType_32BGRA, kCVPixelFormatType_422YpCbCr8:
            guard let base = CVPixelBufferGetBaseAddress(image) else {
                throw ProbeError("Missing packed pixel storage (\(description)).")
            }
            let row = base.assumingMemoryBound(to: UInt8.self) + y * CVPixelBufferGetBytesPerRow(image)
            if format == kCVPixelFormatType_32BGRA {
                return Pixel(bgra: row + x * 4)
            }
            let pair = row + (x / 2) * 4  // Cb Y0 Cr Y1
            return Pixel(luma: pair[1 + (x % 2) * 2], cb: pair[0], cr: pair[2])
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
            guard let yPlane = CVPixelBufferGetBaseAddressOfPlane(image, 0),
                  let uvPlane = CVPixelBufferGetBaseAddressOfPlane(image, 1) else {
                throw ProbeError("Missing luma or chroma plane (\(description)).")
            }
            let luma = yPlane.assumingMemoryBound(to: UInt8.self)[y * CVPixelBufferGetBytesPerRowOfPlane(image, 0) + x]
            let uv = uvPlane.assumingMemoryBound(to: UInt8.self)
                + (y / 2) * CVPixelBufferGetBytesPerRowOfPlane(image, 1) + (x / 2) * 2
            return Pixel(luma: luma, cb: uv[0], cr: uv[1])
        default:
            throw ProbeError("Unsupported source format (\(description)).")
        }
    }

    // Stay inside the active picture with either pillarboxing or center cropping.
    let left = try [height * 3 / 8, height * 5 / 8].map { try pixelAt(x: width * 3 / 8, y: $0) }
    let right = try [height * 3 / 8, height * 5 / 8].map { try pixelAt(x: width * 5 / 8, y: $0) }
    if left.allSatisfy({ $0 == .black }), right.allSatisfy({ $0 == .black }) { return (.black, description) }
    if left.allSatisfy({ $0 == .magenta }), right.allSatisfy({ $0 == .cyan }) {
        return (.magentaCyan, description)
    }
    if left.allSatisfy({ $0 == .cyan }), right.allSatisfy({ $0 == .magenta }) {
        return (.cyanMagenta, description)
    }
    return (.other, description)
}

private func expect(_ pattern: Pattern, phase: String, from queue: CMSimpleQueue,
                    write: (() throws -> Void)? = nil) throws {
    let start = ProcessInfo.processInfo.systemUptime
    let deadline = start + 5
    let writeInterval = 1.0 / 15.0
    var nextWrite = start
    var counts: [Pattern: Int] = [:]
    var missingImages = 0
    var format = "unknown"
    var consecutiveMatches = 0
    while ProcessInfo.processInfo.systemUptime < deadline {
        let now = ProcessInfo.processInfo.systemUptime
        if let write, now >= nextWrite {
            do {
                try write()
            } catch {
                throw ProbeError("\(phase): writing to the ScreenSwoop Camera sink failed: \(error)")
            }
            nextWrite += writeInterval
            if nextWrite <= now { nextWrite = now + writeInterval }
        }
        for _ in 0..<CMSimpleQueueGetCount(queue) {
            guard let element = CMSimpleQueueDequeue(queue) else { break }
            let sample = Unmanaged<CMSampleBuffer>.fromOpaque(element).takeRetainedValue()
            guard let image = sample.imageBuffer else {
                missingImages += 1
                consecutiveMatches = 0
                continue
            }
            let (observed, description) = try inspect(image)
            format = description
            counts[observed, default: 0] += 1
            consecutiveMatches = observed == pattern ? consecutiveMatches + 1 : 0
            if consecutiveMatches == 3 {
                print("\(phase): verified \(pattern.rawValue) on \(format).")
                return
            }
        }
        Thread.sleep(forTimeInterval: 0.005)
    }
    let summary = counts.sorted { $0.key.rawValue < $1.key.rawValue }
        .map { "\($0.key.rawValue)=\($0.value)" }.joined(separator: ", ")
    throw ProbeError("\(phase): timed out waiting for three consecutive \(pattern.rawValue) frames. "
        + "Source format: \(format). Observed: \(summary.isEmpty ? "no image frames" : summary). "
        + "Samples missing an image: \(missingImages).")
}

private func checkLoopback() throws {
    guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
        throw ProbeError("The process running this test needs Camera access to read virtual frames. No access was requested.")
    }
    let (device, stream) = try findSource()
    var storage: Unmanaged<CMSimpleQueue>?
    let copyStatus = CMIOStreamCopyBufferQueue(stream, { _, _, _ in }, nil, &storage)
    let queue = storage?.takeRetainedValue()
    guard copyStatus == noErr, let queue else {
        throw ProbeError("Could not obtain the virtual camera's source queue (OSStatus \(copyStatus)).")
    }
    defer {
        var unregisteredQueue: Unmanaged<CMSimpleQueue>?
        CMIOStreamCopyBufferQueue(stream, nil, nil, &unregisteredQueue)
        unregisteredQueue?.release()
    }
    let startStatus = CMIODeviceStartStream(device, stream)
    guard startStatus == noErr else {
        throw ProbeError("Could not start the virtual camera's source stream (OSStatus \(startStatus)).")
    }
    defer { CMIODeviceStopStream(device, stream) }

    try expect(.black, phase: "Before writing", from: queue)
    let first = try syntheticFrame(magentaOnLeft: true)
    let second = try syntheticFrame(magentaOnLeft: false)
    let camera: VirtualCamera
    do {
        camera = try VirtualCamera()
    } catch {
        throw ProbeError("Could not open the ScreenSwoop Camera writer. Check same-team signing and other writers: \(error)")
    }
    defer { camera.close() }
    try expect(.magentaCyan, phase: "First pattern", from: queue) { try camera.write(first) }
    try expect(.cyanMagenta, phase: "Swapped pattern", from: queue) { try camera.write(second) }
    camera.close()
    try expect(.black, phase: "After closing the writer", from: queue)
}

do {
    try checkLoopback()
    print("ScreenSwoop Camera loopback passed.")
} catch {
    FileHandle.standardError.write(Data("ScreenSwoop Camera loopback failed: \(error.localizedDescription)\n".utf8))
    exit(1)
}
