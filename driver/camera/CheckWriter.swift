// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import CoreVideo
import Foundation
import SwiftDeskHostFull

private struct UnexpectedReader: LocalizedError {
    var errorDescription: String? {
        "The writer reported an active reader. Close other apps using ScreenSwoop Camera before running this check."
    }
}

// Smoke test for the signed development host. Only opens the virtual camera's sink.
// Exercise repeated connection and send enough frames to catch a queue that never drains.
guard VirtualCamera.isAvailable else {
    print("A compatible ScreenSwoop Camera is unavailable. Check the installed extension version and Camera Extensions in System Settings.")
    exit(2)
}

var storage: CVPixelBuffer?
let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
guard CVPixelBufferCreate(nil, 1280, 720, kCVPixelFormatType_32BGRA, attributes, &storage) == kCVReturnSuccess,
      let buffer = storage, CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess,
      let base = CVPixelBufferGetBaseAddress(buffer) else {
    print("Failed to allocate a synthetic video frame.")
    exit(3)
}
base.initializeMemory(as: UInt32.self, repeating: UInt32(0xff000000).littleEndian,
                      count: CVPixelBufferGetBytesPerRow(buffer) * 720 / MemoryLayout<UInt32>.size)
CVPixelBufferUnlockBaseAddress(buffer, [])

do {
    for _ in 0..<2 {
        let camera = try VirtualCamera()
        defer { camera.close() }
        for _ in 0..<36 {
            guard try !camera.hasReaders() else { throw UnexpectedReader() }
            try camera.write(buffer)
            Thread.sleep(forTimeInterval: 1.0 / 30.0)
        }
    }
    print("ScreenSwoop Camera accepted two writer connections and 72 synthetic frames while reporting no readers.")
} catch {
    print("Could not stream to ScreenSwoop Camera: \(error.localizedDescription)")
    exit(4)
}
