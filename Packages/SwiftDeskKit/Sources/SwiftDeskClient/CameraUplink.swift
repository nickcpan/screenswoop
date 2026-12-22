// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import CoreMedia
import CoreVideo
import Foundation
import SwiftDeskCore

/// Capture relinquishes the immutable buffer to the bounded sender.
struct CameraInputFrame: @unchecked Sendable {
    let pixels: CVPixelBuffer
    let time: CMTime
    let deviceID: String
}

extension CameraCapture: InputSource, SelectableInputSource {}

typealias CameraUplink = InputUplink<CameraInputEncoder>

final class CameraInputEncoder: InputEncoder {
    static let kind = StreamKind.camera
    static let capacity = 1
    static let timeout: Error = CameraCaptureError.timedOut
    private let codec: CameraVideoEncoder
    private var lastDeviceID: String?

    required init() throws { codec = try CameraVideoEncoder() }

    static func request(_ id: UInt64) -> ControlMessage { .cameraStart(generation: id) }
    static func stop(_ id: UInt64) -> ControlMessage { .cameraStop(generation: id) }
    static func failure(_ status: InputSharingStatus) -> Error {
        switch status {
        case .busy: return CameraCaptureError.busy
        case .locked: return CameraCaptureError.locked
        default: return CameraCaptureError.unavailable
        }
    }

    func encode(_ frame: CameraInputFrame, generation: UInt64) throws -> Data? {
        let changedDevice = lastDeviceID != frame.deviceID
        lastDeviceID = frame.deviceID
        guard let packet = try codec.encode(frame.pixels, at: frame.time, discontinuity: changedDevice) else { return nil }
        return try WireCodec.encodeCamera(packet, generation: generation)
    }
}
