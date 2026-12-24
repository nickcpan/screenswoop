// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import Foundation
import SwiftDeskCore

extension MicrophoneCapture: InputSource {
    func start(onFrame: @escaping @Sendable ([Float]) -> Void,
               onFailure: @escaping @Sendable (Error) -> Void) async throws {
        try await start(onPCM: onFrame, onFailure: onFailure)
    }
}

extension MicrophoneCapture: SelectableInputSource {}

typealias MicrophoneUplink = InputUplink<MicrophoneInputEncoder>

struct MicrophoneInputEncoder: InputEncoder {
    static let kind = StreamKind.audio
    // A tap callback can contain ~100 ms or ten 512-frame blocks.
    static let capacity = 16
    static let timeout: Error = MicrophoneRedirectionError.unavailable
    static func request(_ id: UInt64) -> ControlMessage { .microphoneStart(generation: id) }
    static func stop(_ id: UInt64) -> ControlMessage { .microphoneStop(generation: id) }
    static func failure(_ status: InputSharingStatus) -> Error {
        switch status {
        case .busy: return MicrophoneRedirectionError.busy
        case .locked: return MicrophoneRedirectionError.locked
        default: return MicrophoneRedirectionError.unavailable
        }
    }

    private let encoder: AudioToolboxEncoder

    init() throws { encoder = try AudioToolboxEncoder(bitrateBps: 96_000) }

    func encode(_ pcm: [Float], generation: UInt64) throws -> Data? {
        let packet = try encoder.encode(pcmFloatInterleaved: pcm,
                                        presentationTimeMicros: DispatchTime.now().uptimeNanoseconds / 1_000)
        guard !packet.payload.isEmpty else { return nil }
        return WireCodec.encodeMicrophone(packet, generation: generation)
    }
}
