// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

@preconcurrency import CoreMedia
import CoreMediaIO
import CoreVideo
import Foundation
import OSLog
import Security

final class CameraProvider: NSObject, CMIOExtensionProviderSource {
    private let camera: CameraDevice
    private(set) var provider: CMIOExtensionProvider!

    init(bundle: Bundle) throws {
        let group = bundle.object(forInfoDictionaryKey: "CMIOExtension") as? [String: String]
        let service = group?["CMIOExtensionMachServiceName"]
        let suffix = ".camera.extension"
        guard let identifier = bundle.bundleIdentifier, identifier.hasSuffix(suffix),
              let team = service?.split(separator: ".").first,
              team.count == 10, team.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) }) else {
            throw CameraExtensionError.invalidSigningConfiguration
        }
        let hostID = String(identifier.dropLast(suffix.count))
        guard hostID.range(of: #"^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$"#, options: .regularExpression) != nil,
              service == "\(team).\(hostID).camera" else { throw CameraExtensionError.invalidSigningConfiguration }
        camera = try CameraDevice(team: String(team), hostID: hostID)
        super.init()
        provider = CMIOExtensionProvider(source: self, clientQueue: camera.queue)
        try provider.addDevice(camera.device)
    }

    var availableProperties: Set<CMIOExtensionProperty> { [.providerManufacturer] }

    func providerProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionProviderProperties {
        let values = CMIOExtensionProviderProperties(dictionary: [:])
        if properties.contains(.providerManufacturer) { values.manufacturer = "ScreenSwoop" }
        return values
    }

    func setProviderProperties(_ providerProperties: CMIOExtensionProviderProperties) throws {}
    func connect(to client: CMIOExtensionClient) throws {}

    func disconnect(from client: CMIOExtensionClient) {
        camera.disconnect(client)
    }
}

enum CameraExtensionError: Error {
    case invalidSigningConfiguration
    case invalidFormat
    case writerUnavailable
}

enum CameraFrameTiming {
    // Never admit stale queued samples, including frames from a previous reader.
    static func accepts(_ timestamp: CMTime, since readerStart: CMTime, at now: CMTime) -> Bool {
        timestamp.isNumeric && timestamp >= readerStart && timestamp <= now &&
            now - timestamp <= CMTime(value: 1, timescale: 3)
    }

    // A picture already on screen can bridge one H.264 recovery interval
    // plus transport jitter. Reader and writer stops still clear it immediately.
    static func canRepeat(_ timestamp: CMTime, at now: CMTime) -> Bool {
        timestamp.isNumeric && timestamp <= now && now - timestamp <= CMTime(value: 5, timescale: 4)
    }
}

private final class CameraDevice: NSObject, CMIOExtensionDeviceSource, @unchecked Sendable {
    static let width = 1280
    static let height = 720
    static let duration = CameraOutput.duration
    private static let clock = CMClockGetHostTimeClock()
    private static let log = Logger(subsystem: "xyz.pan1c.remote.camera.extension", category: "Writer")
    private static let readersProperty = CMIOExtensionProperty(rawValue: "4cc_ssr3_glob_0000")

    // CoreMediaIO delivers provider and stream requests on this same queue.
    let queue = DispatchQueue(label: "xyz.pan1c.remote.camera.streams", qos: .userInitiated)
    let writerFormat: CMIOExtensionStreamFormat
    let outputs: [CameraOutput]
    var outputIndex = 0 {
        willSet { if newValue != outputIndex { outputs[outputIndex].invalidate() } }
    }
    private let writerRequirement: SecRequirement
    private(set) var device: CMIOExtensionDevice!
    private var source: CameraStream!
    private var sink: CameraStream!
    private var timer: DispatchSourceTimer?
    private var sourceClients = 0
    private var firstReaderStartedAt: CMTime?
    private var writer: CMIOExtensionClient?
    private var writerRunning = false
    private var writerGeneration: UInt64 = 0
    private var consuming = false
    private var outputFailed = false
    private var frame: CMSampleBuffer? {
        didSet { outputs[outputIndex].invalidate() }
    }

    init(team: String, hostID: String) throws {
        var requirement: SecRequirement?
        let expression = "anchor apple generic and identifier \"\(hostID)\" and certificate leaf[subject.OU] = \"\(team)\""
        guard SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess,
              let requirement else {
            throw CameraExtensionError.invalidSigningConfiguration
        }
        writerRequirement = requirement

        var pixels: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        guard CVPixelBufferCreate(nil, Self.width, Self.height, kCVPixelFormatType_32BGRA, attributes, &pixels) == kCVReturnSuccess,
              let pixels, CVPixelBufferLockBaseAddress(pixels, []) == kCVReturnSuccess else {
            throw CameraExtensionError.invalidFormat
        }
        guard let base = CVPixelBufferGetBaseAddress(pixels) else {
            CVPixelBufferUnlockBaseAddress(pixels, [])
            throw CameraExtensionError.invalidFormat
        }
        fillBlack(base, bytesPerRow: CVPixelBufferGetBytesPerRow(pixels), height: Self.height)
        CVPixelBufferUnlockBaseAddress(pixels, [])
        outputs = try CameraOutput.formats(black: pixels)

        var description: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels,
                                                            formatDescriptionOut: &description) == noErr,
              let description else {
            throw CameraExtensionError.invalidFormat
        }
        writerFormat = CMIOExtensionStreamFormat(formatDescription: description, maxFrameDuration: Self.duration,
                                                 minFrameDuration: Self.duration, validFrameDurations: nil)
        super.init()

        device = CMIOExtensionDevice(localizedName: "ScreenSwoop Camera",
                                     deviceID: UUID(uuidString: "2078863D-B2A5-48B1-8B80-5016460C8A94")!,
                                     legacyDeviceID: "xyz.pan1c.remote.camera.device", source: self)
        source = CameraStream(camera: self, direction: .source,
                              id: UUID(uuidString: "6CC14576-D6FB-4573-A3AD-CB4531512E1F")!)
        sink = CameraStream(camera: self, direction: .sink,
                            id: UUID(uuidString: "BCCB0545-985D-40B8-981B-DCEB39CDCD8F")!)
        try device.addStream(source.stream)
        try device.addStream(sink.stream)
    }

    var availableProperties: Set<CMIOExtensionProperty> { [.deviceModel, Self.readersProperty] }

    private var readersState: CMIOExtensionPropertyState<AnyObject> {
        CMIOExtensionPropertyState(value: (sourceClients > 0 ? "1" : "0") as NSString,
                                   attributes: .readOnlyPropertyAttribute)
    }

    func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionDeviceProperties {
        let values = CMIOExtensionDeviceProperties(dictionary: [:])
        if properties.contains(.deviceModel) { values.model = "ScreenSwoop Camera" }
        if properties.contains(Self.readersProperty) {
            values.setPropertyState(readersState, forProperty: Self.readersProperty)
        }
        return values
    }

    func setDeviceProperties(_ deviceProperties: CMIOExtensionDeviceProperties) throws {}

    func reserveWriter(_ client: CMIOExtensionClient) -> Bool {
        guard writer == nil else { return false }
        let pid = client.pid
        guard pid > 0 else {
            Self.log.error("Camera writer authorization failed because CoreMediaIO did not provide a valid process ID.")
            return false
        }
        // A camera extension cannot read the calling process's app bundle. Ask Security
        // for the running code's signature and still require our team and Direct's ID.
        let attributes = [
            kSecGuestAttributePid: NSNumber(value: pid),
            kSecGuestAttributeDynamicCode: NSNumber(value: true)
        ] as CFDictionary
        var code: SecCode?
        let lookupStatus = SecCodeCopyGuestWithAttributes(nil, attributes, [], &code)
        guard lookupStatus == errSecSuccess, let code else {
            Self.log.error("Camera writer process \(pid, privacy: .public) could not be resolved by SecCode (OSStatus \(lookupStatus, privacy: .public)).")
            return false
        }
        let validationStatus = SecCodeCheckValidity(code, [], writerRequirement)
        guard validationStatus == errSecSuccess else {
            Self.log.error("Camera writer process \(pid, privacy: .public) failed its signing requirement (OSStatus \(validationStatus, privacy: .public)).")
            return false
        }
        writer = client
        let generation = writerGeneration
        queue.asyncAfter(deadline: .now() + .seconds(1)) { [weak self] in
            guard let self, writerGeneration == generation, !writerRunning else { return }
            stop(.sink)
        }
        return true
    }

    func disconnect(_ client: CMIOExtensionClient) {
        if writer?.clientID == client.clientID { stop(.sink) }
    }

    func start(_ direction: CMIOExtensionStream.Direction) throws {
        if direction == .source {
            sourceClients += 1
            if sourceClients == 1 {
                firstReaderStartedAt = Self.clock.time
                device.notifyPropertiesChanged([Self.readersProperty: readersState])
            }
        } else {
            guard writer != nil else { throw CameraExtensionError.writerUnavailable }
            writerRunning = true
        }
        updateTimer()
    }

    func stop(_ direction: CMIOExtensionStream.Direction) {
        if direction == .source {
            guard sourceClients > 0 else { return }
            sourceClients -= 1
            if sourceClients == 0 {
                firstReaderStartedAt = nil
                frame = nil
                device.notifyPropertiesChanged([Self.readersProperty: readersState])
            }
        } else {
            writerGeneration &+= 1
            writer = nil
            writerRunning = false
            consuming = false
            frame = nil
        }
        updateTimer()
    }

    private func updateTimer() {
        if sourceClients > 0 || writerRunning {
            guard timer == nil else { return }
            let tick = DispatchSource.makeTimerSource(queue: queue)
            tick.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / Int(CameraOutput.duration.timescale)), leeway: .milliseconds(2))
            tick.setEventHandler { [weak self] in self?.tick() }
            timer = tick
            tick.resume()
        } else {
            timer?.cancel()
            timer = nil
        }
    }

    private func tick() {
        if writerRunning, let writer, !consuming {
            consume(from: writer)
        }
        let now = Self.clock.time
        if let frame, !CameraFrameTiming.canRepeat(frame.presentationTimeStamp, at: now) { self.frame = nil }
        guard sourceClients > 0 else { return }

        let output = outputs[outputIndex]
        let time = CMTimeConvertScale(now, timescale: 1_000_000_000, method: .roundTowardZero)
        guard time.value >= 0 else { return }
        let sample: CMSampleBuffer
        do {
            sample = try output.sample(for: frame?.imageBuffer, at: now)
            outputFailed = false
        } catch {
            if !outputFailed {
                Self.log.error("Camera sample creation failed (code \((error as NSError).code, privacy: .public)).")
                outputFailed = true
            }
            // A stalled preview can leave the previous picture visible.
            guard frame != nil, let blank = try? output.sample(for: nil, at: now) else { return }
            sample = blank
        }
        source.stream.send(sample, discontinuity: [], hostTimeInNanoseconds: UInt64(time.value))
    }

    private func consume(from client: CMIOExtensionClient) {
        consuming = true
        let generation = writerGeneration
        sink.stream.consumeSampleBuffer(from: client) { [weak self] sample, sequence, _, hasMore, _ in
            guard let self else { return }
            let received = ReceivedSample(sample: sample, sequence: sequence, hasMore: hasMore)
            queue.async { self.receive(received, generation: generation) }
        }
    }

    private func receive(_ received: ReceivedSample, generation: UInt64) {
        guard generation == writerGeneration, writerRunning else { return }
        consuming = false
        guard let sample = received.sample else { return }
        defer {
            if received.hasMore, let writer { consume(from: writer) }
        }

        let now = Self.clock.time
        let time = CMTimeConvertScale(now, timescale: 1_000_000_000, method: .roundTowardZero)
        if time.value >= 0 {
            sink.stream.notifyScheduledOutputChanged(CMIOExtensionScheduledOutput(
                sequenceNumber: received.sequence, hostTimeInNanoseconds: UInt64(time.value)))
        }

        // Continue draining the writer while idle. Display only samples submitted
        // since the current group of readers started.
        guard let firstReaderStartedAt,
              CameraFrameTiming.accepts(sample.presentationTimeStamp, since: firstReaderStartedAt, at: now),
              let pixels = sample.imageBuffer, CVPixelBufferGetWidth(pixels) == Self.width,
              CVPixelBufferGetHeight(pixels) == Self.height,
              CVPixelBufferGetPixelFormatType(pixels) == kCVPixelFormatType_32BGRA else { return }
        frame = sample
    }

    // CoreMediaIO hands off an immutable queued sample. It is read on the camera queue.
    private struct ReceivedSample: @unchecked Sendable {
        let sample: CMSampleBuffer?
        let sequence: UInt64
        let hasMore: Bool
    }
}

private final class CameraStream: NSObject, CMIOExtensionStreamSource {
    private unowned let camera: CameraDevice
    private let direction: CMIOExtensionStream.Direction
    private(set) var stream: CMIOExtensionStream!

    init(camera: CameraDevice, direction: CMIOExtensionStream.Direction, id: UUID) {
        self.camera = camera
        self.direction = direction
        super.init()
        let name = direction == .source ? "ScreenSwoop Camera" : "ScreenSwoop Camera Writer"
        stream = CMIOExtensionStream(localizedName: name, streamID: id, direction: direction,
                                     clockType: .hostTime, source: self)
    }

    var formats: [CMIOExtensionStreamFormat] {
        direction == .source ? camera.outputs.map(\.format) : [camera.writerFormat]
    }

    private var duration: CMTime { direction == .source ? CameraOutput.duration : CameraDevice.duration }

    var availableProperties: Set<CMIOExtensionProperty> {
        var properties: Set<CMIOExtensionProperty> = [.streamActiveFormatIndex, .streamFrameDuration]
        if direction == .sink {
            properties.formUnion([.streamSinkBufferQueueSize, .streamSinkBuffersRequiredForStartup])
        }
        return properties
    }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let values = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) { values.activeFormatIndex = direction == .source ? camera.outputIndex : 0 }
        if properties.contains(.streamFrameDuration) { values.frameDuration = duration }
        if direction == .sink {
            if properties.contains(.streamSinkBufferQueueSize) { values.sinkBufferQueueSize = 3 }
            if properties.contains(.streamSinkBuffersRequiredForStartup) { values.sinkBuffersRequiredForStartup = 1 }
        }
        return values
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {
        if let requested = streamProperties.frameDuration, CMTimeCompare(requested, duration) != 0 {
            throw CameraExtensionError.invalidFormat
        }
        if let index = streamProperties.activeFormatIndex {
            guard formats.indices.contains(index) else { throw CameraExtensionError.invalidFormat }
            if direction == .source { camera.outputIndex = index }
        }
    }

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
        direction == .source || camera.reserveWriter(client)
    }

    func startStream() throws { try camera.start(direction) }
    func stopStream() throws { camera.stop(direction) }
}

private func fillBlack(_ address: UnsafeMutableRawPointer, bytesPerRow: Int, height: Int) {
    let count = bytesPerRow / MemoryLayout<UInt32>.size * height
    address.initializeMemory(as: UInt32.self, repeating: UInt32(0xff000000).littleEndian, count: count)
}
