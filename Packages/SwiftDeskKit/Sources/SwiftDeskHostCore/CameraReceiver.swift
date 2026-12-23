// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import CoreVideo
import Foundation
import SwiftDeskCore

/// Receives 1280 × 720 BGRA frames with IOSurface backing.
public protocol HostCameraSink: HostInputSink where Frame == CVPixelBuffer {}

public enum CameraRedirectionError: Error, Sendable {
    case unavailable
    case busy
}

typealias CameraReceiver = InputReceiver<CameraInputDecoder>

struct CameraInputDecoder: InputDecoder {
    // A burst may include the keyframe and all its dependents. Keep a
    // one-second recovery interval plus one packet for capture-time rounding.
    static let bufferCapacity = Int(CameraFrameCodec.fps) + 1
    static let catchUpInterval = Duration.nanoseconds(1_000_000_000 / Int(CameraFrameCodec.fps))
    private let codec = CameraVideoDecoder()

    static func open(_ runtime: any HostRuntime) throws -> any HostInputSink<CVPixelBuffer> {
        try runtime.openCamera().inputSink
    }

    static func unpack(_ data: Data) throws -> (UInt64, VideoPacket) {
        try WireCodec.decodeCamera(data)
    }

    func decode(_ packet: VideoPacket) throws -> CVPixelBuffer? {
        codec.decode(packet)
    }
}
