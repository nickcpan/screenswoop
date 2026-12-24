// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import AVFoundation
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

public struct CameraDevice: Identifiable, Equatable, Sendable {
    public enum Position: Sendable { case front, back, unspecified }
    public let id: String
    public let name: String
    public let position: Position

    public init(id: String, name: String, position: Position) {
        self.id = id
        self.name = name
        self.position = position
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
    private var output: AVCaptureVideoDataOutput?
    private var input: AVCaptureDeviceInput?
    private var deviceID: String?
    private var disconnectObserver: NSObjectProtocol?
    private var reportFailure: (@Sendable (Error) -> Void)?
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?
    private var observers: [NSObjectProtocol] = []

    // Frame queue only.
    private var nextFrame: UInt64 = 0
    private var activeConnection: AVCaptureConnection?
    private var captureDeviceID = ""
    private var deliver: (@Sendable (CameraInputFrame) -> Void)?

    init(deviceID: String? = nil) {
        self.deviceID = deviceID
    }

    static func availableDevices() -> [CameraDevice] {
        devices().filter { !isLoopback($0) && captureFormat(for: $0) != nil }.map { device in
            let position: CameraDevice.Position = switch device.position {
            case .front: .front
            case .back: .back
            default: .unspecified
            }
            return CameraDevice(id: device.uniqueID, name: device.localizedName, position: position)
        }
    }

    static func validateSelection(_ id: String?) throws {
        if let id { _ = try device(for: id) }
    }

    private static func devices() -> [AVCaptureDevice] {
        #if os(iOS)
        let types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .external]
        #else
        var types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .external]
        if #available(macOS 14, *) { types.append(.continuityCamera) }
        #endif
        return AVCaptureDevice.DiscoverySession(
            deviceTypes: types, mediaType: .video, position: .unspecified
        ).devices
    }

    private static func device(for id: String?) throws -> AVCaptureDevice {
        let devices = devices()
        if let id {
            guard let device = devices.first(where: { $0.uniqueID == id }) else { throw CameraCaptureError.unavailable }
            guard !isLoopback(device) else { throw CameraCaptureError.virtualCamera }
            guard captureFormat(for: device) != nil else { throw CameraCaptureError.unavailable }
            return device
        }
        let supported = devices.filter { !isLoopback($0) && captureFormat(for: $0) != nil }
        #if os(iOS)
        let preferred = supported.first { $0.position == .front }
        #else
        let preferred = supported.first { $0.deviceType == .builtInWideAngleCamera }
        #endif
        guard let device = preferred ?? supported.first else { throw CameraCaptureError.unavailable }
        return device
    }

    private static func captureFormat(for device: AVCaptureDevice) -> AVCaptureDevice.Format? {
        let fps = Double(CameraFrameCodec.fps)
        return device.formats.filter { format in
            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return size.width >= CameraFrameCodec.width && size.height >= CameraFrameCodec.height &&
                format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= fps && $0.maxFrameRate >= fps }
        }.min { lhs, rhs in
            let left = CMVideoFormatDescriptionGetDimensions(lhs.formatDescription)
            let right = CMVideoFormatDescriptionGetDimensions(rhs.formatDescription)
            return Int64(left.width) * Int64(left.height) < Int64(right.width) * Int64(right.height)
        }
    }

    private static func configure(_ device: AVCaptureDevice, format: AVCaptureDevice.Format) throws {
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }
        device.activeFormat = format
        let interval = CMTime(value: 1, timescale: CameraFrameCodec.fps)
        device.activeVideoMinFrameDuration = interval
        device.activeVideoMaxFrameDuration = interval
    }

    func selectDevice(id: String?) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            sessionQueue.async {
                continuation.resume(with: Result { try self.switchDevice(to: id) })
            }
        }
    }

    private func switchDevice(to id: String?) throws {
        guard lock.withLock({ !cancelled }) else { throw CancellationError() }
        let device = try Self.device(for: id)
        guard let session, let output, let input else {
            deviceID = id
            return
        }
        guard device.uniqueID != input.device.uniqueID else {
            deviceID = id
            return
        }
        guard let format = Self.captureFormat(for: device) else { throw CameraCaptureError.unavailable }
        let replacement = try AVCaptureDeviceInput(device: device)
        frameQueue.sync { activeConnection = nil }
        session.beginConfiguration()
        output.videoSettings = nil
        session.removeInput(input)
        do {
            guard session.canAddInput(replacement) else { throw CameraCaptureError.unavailable }
            session.addInput(replacement)
            do {
                try Self.configure(device, format: format)
            } catch {
                session.removeInput(replacement)
                throw error
            }
        } catch {
            if session.canAddInput(input) {
                session.addInput(input)
                session.commitConfiguration()
                observeDevice(input.device, output: output)
            } else {
                session.commitConfiguration()
                reportFailure?(CameraCaptureError.unavailable)
            }
            throw error
        }
        session.commitConfiguration()
        self.input = replacement
        deviceID = id
        observeDevice(device, output: output)
    }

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

    func start(onFrame: @escaping @Sendable (CameraInputFrame) -> Void,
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

    private func startSession(onFrame: @escaping @Sendable (CameraInputFrame) -> Void,
                              onFailure: @escaping @Sendable (Error) -> Void) throws {
        guard lock.withLock({ allowed }) else { throw CancellationError() }
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            throw CameraCaptureError.permissionDenied
        }
        let device = try Self.device(for: deviceID)
        guard let format = Self.captureFormat(for: device) else { throw CameraCaptureError.unavailable }
        let input = try AVCaptureDeviceInput(device: device)
        let session = AVCaptureSession()
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        guard session.canAddInput(input), session.canAddOutput(output) else { throw CameraCaptureError.unavailable }

        session.beginConfiguration()
        session.addInput(input)
        #if os(iOS)
        session.sessionPreset = .inputPriority
        #endif
        session.addOutput(output)
        do {
            try Self.configure(device, format: format)
        } catch {
            session.commitConfiguration()
            throw error
        }
        session.commitConfiguration()
        self.session = session
        self.output = output
        self.input = input

        // Failure callbacks run off capture queues so the owning client can
        // synchronously stop hardware without joining a queue it already owns.
        let report: @Sendable (Error) -> Void = { [weak self] error in
            guard let self, self.lock.withLock({ self.allowed }) else { return }
            Task { onFailure(error) }
        }
        reportFailure = report
        frameQueue.sync { deliver = onFrame }
        observeDevice(device, output: output)
        output.setSampleBufferDelegate(self, queue: frameQueue)
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { _ in
            report(CameraCaptureError.interrupted)
        })
        observers.append(center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { _ in
            report(CameraCaptureError.interrupted)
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

    private func observeDevice(_ device: AVCaptureDevice, output: AVCaptureVideoDataOutput) {
        let preferredFormats = [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_32BGRA]
        if let preferred = preferredFormats.first(where: { output.availableVideoPixelFormatTypes.contains($0) }) {
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: preferred]
        } else {
            output.videoSettings = nil
        }
        if let disconnectObserver { NotificationCenter.default.removeObserver(disconnectObserver) }
        disconnectObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification, object: device, queue: nil
        ) { [weak self] _ in
            let id = device.uniqueID
            self?.sessionQueue.async { [weak self] in
                guard let self, self.input?.device.uniqueID == id else { return }
                self.reportFailure?(CameraCaptureError.unavailable)
            }
        }

        rotationObservation?.invalidate()
        rotationObservation = nil
        rotation = nil
        let connection = output.connection(with: .video)
        if let connection {
            let rotation = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
            let angle = rotation.videoRotationAngleForHorizonLevelCapture
            if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
            self.rotation = rotation
            rotationObservation = rotation.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.new]) {
                [weak self, weak rotation, weak connection] _, change in
                guard let angle = change.newValue else { return }
                self?.sessionQueue.async { [weak self, weak rotation, weak connection] in
                    guard let self, let rotation, self.rotation === rotation,
                          let connection, connection.isVideoRotationAngleSupported(angle) else { return }
                    connection.videoRotationAngle = angle
                }
            }
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }
        }
        frameQueue.sync {
            activeConnection = connection
            captureDeviceID = device.uniqueID
            nextFrame = 0
        }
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
            if let disconnectObserver { NotificationCenter.default.removeObserver(disconnectObserver) }
            disconnectObserver = nil
            reportFailure = nil
            output?.setSampleBufferDelegate(nil, queue: nil)
            output = nil
            input = nil
            rotationObservation?.invalidate()
            rotationObservation = nil
            rotation = nil
            session?.stopRunning()
            session = nil
            frameQueue.sync {
                activeConnection = nil
                deliver = nil
            }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let now = DispatchTime.now().uptimeNanoseconds
        let tolerance: UInt64 = 2_000_000
        guard connection === activeConnection, now + tolerance >= nextFrame,
              lock.withLock({ allowed }),
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let interval = 1_000_000_000 / UInt64(CameraFrameCodec.fps)
        nextFrame = max(nextFrame + interval, now + interval - tolerance)
        let time = CMTime(value: Int64(now / 1000), timescale: 1_000_000)
        deliver?(CameraInputFrame(pixels: pixelBuffer, time: time, deviceID: captureDeviceID))
    }

    private static func isLoopback(_ device: AVCaptureDevice) -> Bool {
        let id = device.uniqueID.lowercased()
        return id == "2078863d-b2a5-48b1-8b80-5016460c8a94"
            || id == "xyz.pan1c.remote.camera.device"
            || device.localizedName == "ScreenSwoop Camera"
    }
}
