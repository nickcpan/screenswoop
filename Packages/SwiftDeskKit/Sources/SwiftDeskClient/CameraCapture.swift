// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import AVFoundation
import CoreImage
import Foundation
import SwiftDeskCore
#if os(iOS)
import UIKit
#endif

public enum CameraCaptureError: LocalizedError, Sendable {
    case permissionDenied
    case unavailable
    case busy
    case locked
    case timedOut
    case interrupted
    case conversionFailed
    case virtualCamera

    public var errorDescription: String? {
        switch self {
        case .permissionDenied: "Camera access was denied."
        case .unavailable: "A camera is unavailable on this device or the remote Mac."
        case .busy: "Camera sharing is already in use."
        case .locked: "Unlock the remote Mac before sharing your camera."
        case .timedOut: "The remote Mac did not respond to the camera request."
        case .interrupted: "Camera capture was interrupted."
        case .conversionFailed: "A camera frame could not be converted."
        case .virtualCamera: "ScreenSwoop Camera cannot be used as the local camera."
        }
    }
}

/// AVCapture session configuration and frame delivery are each serialized.
/// stop() invalidates consent before joining the session queue.
final class CameraCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let sessionQueue = DispatchQueue(label: "xyz.pan1c.remote.camera.control", qos: .userInitiated)
    private let frameQueue = DispatchQueue(label: "xyz.pan1c.remote.camera.frames", qos: .userInitiated)
    private let lock = NSLock()
    private var allowed = false
    private var cancelled = false

    // Session queue only.
    private var session: AVCaptureSession?
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?
    private var observers: [NSObjectProtocol] = []

    // Frame queue only.
    private var nextFrame: UInt64 = 0
    private var codec: CameraFrameCodec?
    private var deliver: (@Sendable (Data) -> Void)?
    private var fail: (@Sendable (Error) -> Void)?

    func authorize() async throws {
        try Task.checkCancellation()
        let granted: Bool
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: granted = true
        case .notDetermined: granted = await AVCaptureDevice.requestAccess(for: .video)
        default: granted = false
        }
        try Task.checkCancellation()
        guard granted else { throw CameraCaptureError.permissionDenied }
    }

    func start(onFrame: @escaping @Sendable (Data) -> Void,
               onFailure: @escaping @Sendable (Error) -> Void) async throws {
        try Task.checkCancellation()
        try lock.withLock {
            guard !cancelled else { throw CancellationError() }
            guard !allowed else { throw CameraCaptureError.busy }
            allowed = true
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                sessionQueue.async {
                    continuation.resume(with: Result {
                        try self.startSession(onFrame: onFrame, onFailure: onFailure)
                    })
                }
            }
            try Task.checkCancellation()
        } onCancel: {
            self.stop()
        }
    }

    private func startSession(onFrame: @escaping @Sendable (Data) -> Void,
                              onFailure: @escaping @Sendable (Error) -> Void) throws {
        guard lock.withLock({ allowed }) else { throw CancellationError() }
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            throw CameraCaptureError.permissionDenied
        }
        #if os(iOS)
        let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
        #else
        // Prefer a Mac's built-in camera. External physical cameras remain usable
        // on desktops without one.
        let candidates = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external], mediaType: .video, position: .unspecified
        ).devices
        let device = candidates.first { $0.deviceType == .builtInWideAngleCamera && !Self.isLoopback($0) }
            ?? candidates.first { !Self.isLoopback($0) }
        #endif
        guard let device else { throw CameraCaptureError.unavailable }
        guard !Self.isLoopback(device) else { throw CameraCaptureError.virtualCamera }
        let input = try AVCaptureDeviceInput(device: device)
        let session = AVCaptureSession()
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        guard session.canSetSessionPreset(.vga640x480), session.canAddInput(input), session.canAddOutput(output) else {
            throw CameraCaptureError.unavailable
        }

        session.beginConfiguration()
        session.addInput(input)
        session.sessionPreset = .vga640x480
        session.addOutput(output)
        session.commitConfiguration()
        if device.activeFormat.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= 15 && $0.maxFrameRate >= 15 }) {
            try device.lockForConfiguration()
            let interval = CMTime(value: 1, timescale: 15)
            device.activeVideoMinFrameDuration = interval
            device.activeVideoMaxFrameDuration = interval
            device.unlockForConfiguration()
        }

        self.session = session
        if let connection = output.connection(with: .video) {
            let rotation = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
            let angle = rotation.videoRotationAngleForHorizonLevelCapture
            if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
            self.rotation = rotation
            rotationObservation = rotation.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.new]) {
                [weak self, weak session, weak connection] _, change in
                guard let angle = change.newValue else { return }
                self?.sessionQueue.async { [weak self, weak session, weak connection] in
                    guard let self, let session, self.session === session,
                          let connection, connection.isVideoRotationAngleSupported(angle) else { return }
                    connection.videoRotationAngle = angle
                }
            }
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }
        }

        // Failure callbacks run off capture queues so the owning client can
        // synchronously stop hardware without joining a queue it already owns.
        let report: @Sendable (Error) -> Void = { [weak self] error in
            guard let self, self.lock.withLock({ self.allowed }) else { return }
            Task { onFailure(error) }
        }
        frameQueue.sync {
            codec = CameraFrameCodec()
            deliver = onFrame
            fail = report
        }
        output.setSampleBufferDelegate(self, queue: frameQueue)
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { _ in
            report(CameraCaptureError.interrupted)
        })
        observers.append(center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { _ in
            report(CameraCaptureError.interrupted)
        })
        observers.append(center.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: device, queue: nil) { _ in
            report(CameraCaptureError.unavailable)
        })
        #if os(iOS)
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { _ in
            report(CameraCaptureError.interrupted)
        })
        #endif

        guard lock.withLock({ allowed }) else { throw CancellationError() }
        session.startRunning()
        guard session.isRunning else { throw CameraCaptureError.unavailable }
    }

    func stop() {
        let shouldStop = lock.withLock {
            guard !cancelled else { return false }
            cancelled = true
            defer { allowed = false }
            return allowed
        }
        guard shouldStop else { return }
        sessionQueue.sync {
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers.removeAll()
            rotationObservation?.invalidate()
            rotationObservation = nil
            rotation = nil
            session?.stopRunning()
            session = nil
            frameQueue.sync {
                codec = nil
                deliver = nil
                fail = nil
            }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let now = DispatchTime.now().uptimeNanoseconds
        // Camera callbacks can arrive slightly early. Advance the deadline by
        // one interval while preventing catch-up bursts after a long pause.
        let tolerance: UInt64 = 2_000_000
        guard now + tolerance >= nextFrame,
              lock.withLock({ allowed }), let codec,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let interval = CameraFrameCodec.frameIntervalNanos
        nextFrame = max(nextFrame + interval, now + interval - tolerance)
        do {
            if let jpeg = try codec.encode(CIImage(cvPixelBuffer: pixelBuffer)), lock.withLock({ allowed }) {
                deliver?(jpeg)
            }
        } catch {
            fail?(CameraCaptureError.conversionFailed)
        }
    }

    private static func isLoopback(_ device: AVCaptureDevice) -> Bool {
        let id = device.uniqueID.lowercased()
        return id == "2078863d-b2a5-48b1-8b80-5016460c8a94"
            || id == "xyz.pan1c.remote.camera.device"
            || device.localizedName == "ScreenSwoop Camera"
    }
}
