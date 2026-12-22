// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import CoreVideo
import Foundation
import SwiftDeskCore

/// Receives 640 × 480 BGRA frames with IOSurface backing.
public protocol HostCameraSink: HostInputSink where Frame == CVPixelBuffer {}

public enum CameraRedirectionError: Error, Sendable {
    case unavailable
    case busy
}

typealias CameraReceiver = InputReceiver<CameraInputDecoder>

struct CameraInputDecoder: InputDecoder {
    static let bufferCapacity = 1
    // Allow a small amount of arrival jitter above the 15 fps capture rate.
    static let minimumIntervalNanos: UInt64 = 1_000_000_000 / 18
    private let codec = CameraFrameCodec()

    static func open(_ runtime: any HostRuntime) throws -> any HostInputSink<CVPixelBuffer> {
        try runtime.openCamera().inputSink
    }

    static func unpack(_ data: Data) throws -> (UInt64, Data) {
        try WireCodec.decodeCamera(data)
    }

    func decode(_ jpeg: Data) throws -> CVPixelBuffer? {
        try codec.decode(jpeg)
    }
}
