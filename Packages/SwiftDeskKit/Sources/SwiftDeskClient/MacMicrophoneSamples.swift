// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

#if os(macOS)
import AVFoundation
import SwiftDeskCore

/// Each capture owns its delegate and scratch buffer. Late callbacks cannot
/// write into the next capture's pipeline after a device change.
final class MacMicrophoneSamples: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                      sampleRate: AudioToolboxEncoder.sampleRate,
                                      channels: AudioToolboxEncoder.channels, interleaved: true)!
    let queue = DispatchQueue(label: "xyz.pan1c.remote.microphone.samples", qos: .userInitiated)
    private let buffer: AVAudioPCMBuffer
    private let receive: (AVAudioPCMBuffer) -> Void
    private let onFailure: (Error) -> Void
    private var failed = false

    init(receive: @escaping (AVAudioPCMBuffer) -> Void, onFailure: @escaping (Error) -> Void) throws {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: 8192) else {
            throw MicrophoneCaptureError.unavailable
        }
        self.buffer = buffer
        self.receive = receive
        self.onFailure = onFailure
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        consume(sampleBuffer)
    }

    func consume(_ sample: CMSampleBuffer) {
        guard !failed, sample.numSamples > 0 else { return }
        guard let description = sample.formatDescription,
              let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
              stream.mFormatID == kAudioFormatLinearPCM,
              stream.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              stream.mFormatFlags & (kAudioFormatFlagIsNonInterleaved | kAudioFormatFlagIsBigEndian) == 0,
              stream.mBitsPerChannel == 32, stream.mBytesPerFrame == 8,
              stream.mChannelsPerFrame == Self.format.channelCount,
              stream.mSampleRate == Self.format.sampleRate,
              sample.numSamples <= buffer.frameCapacity else {
            failed = true
            onFailure(MicrophoneCaptureError.conversionFailed)
            return
        }
        buffer.frameLength = AVAudioFrameCount(sample.numSamples)
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sample, at: 0, frameCount: Int32(sample.numSamples), into: buffer.mutableAudioBufferList
        )
        guard status == noErr else {
            failed = true
            onFailure(NSError(domain: NSOSStatusErrorDomain, code: Int(status)))
            return
        }
        receive(buffer)
    }
}
#endif
