// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import Foundation
import SwiftDeskCore

/// Receives blocks of 512 mono Float32 samples at 48 kHz.
public protocol HostMicrophoneSink: HostInputSink where Frame == [Float] {}

typealias MicrophoneReceiver = InputReceiver<MicrophoneInputDecoder>

struct MicrophoneInputDecoder: InputDecoder {
    static let bufferCapacity = 16
    static let minimumIntervalNanos: UInt64 = 0
    private let decoder: AudioToolboxDecoder

    init() throws { decoder = try AudioToolboxDecoder() }

    static func open(_ runtime: any HostRuntime) throws -> any HostInputSink<[Float]> {
        try runtime.openMicrophone().inputSink
    }

    static func unpack(_ data: Data) throws -> (UInt64, AudioPacket) {
        try WireCodec.decodeMicrophone(data)
    }

    func decode(_ packet: AudioPacket) throws -> [Float]? {
        let pcm = try decoder.decode(packet)
        guard !pcm.isEmpty else { return nil }
        guard pcm.count == 1024 else { throw AudioCodecError.invalidPCMFrameCount(pcm.count) }
        return stride(from: 0, to: pcm.count, by: 2).map { i in
            let value = (pcm[i] + pcm[i + 1]) * 0.5
            return value.isFinite ? max(-1, min(1, value)) : 0
        }
    }
}
