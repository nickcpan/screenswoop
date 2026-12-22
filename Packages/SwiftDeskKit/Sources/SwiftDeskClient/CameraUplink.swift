// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import Foundation
import SwiftDeskCore

extension CameraCapture: InputSource {}

typealias CameraUplink = InputUplink<CameraInputEncoder>

struct CameraInputEncoder: InputEncoder {
    static let kind = StreamKind.camera
    static let capacity = 1
    static let timeout: Error = CameraCaptureError.timedOut
    static func request(_ id: UInt64) -> ControlMessage { .cameraStart(generation: id) }
    static func stop(_ id: UInt64) -> ControlMessage { .cameraStop(generation: id) }
    static func failure(_ status: InputSharingStatus) -> Error {
        switch status {
        case .busy: return CameraCaptureError.busy
        case .locked: return CameraCaptureError.locked
        default: return CameraCaptureError.unavailable
        }
    }

    func encode(_ jpeg: Data, generation: UInt64) throws -> Data? {
        try WireCodec.encodeCamera(jpeg, generation: generation)
    }
}
