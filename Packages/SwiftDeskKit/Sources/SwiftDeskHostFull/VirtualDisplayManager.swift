// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

#if os(macOS)
import AppKit
import CoreGraphics
import Darwin
import Foundation
import ObjectiveC

public enum VirtualDisplayError: Error, LocalizedError {
    case apiUnavailable
    case creationFailed
    case settingsRejected
    case modeUnavailable

    public var errorDescription: String? {
        switch self {
        case .apiUnavailable:
            return "macOS CGVirtualDisplay runtime API is not available on this system."
        case .creationFailed:
            return "Failed to instantiate macOS virtual display."
        case .settingsRejected:
            return "macOS rejected the requested virtual display resolution."
        case .modeUnavailable:
            return "macOS could not activate the requested virtual display mode."
        }
    }
}

public struct VirtualDisplayGeometry: Sendable, Equatable {
    public let displayID: CGDirectDisplayID
    public let logicalWidth: Int
    public let logicalHeight: Int
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let scaleFactor: Double
}

public struct SavedPhysicalDisplay: Sendable, Equatable {
    public let displayID: CGDirectDisplayID
    public let origin: CGPoint
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let scaleFactor: Double
    public let isPrimary: Bool
}

/// The layout before Fit and the monitors actually disabled can differ on wake.
struct PhysicalDisplayIsolation {
    enum Outcome { case unchanged, submitted, confirmed, waiting, failed }
    private(set) var original: [SavedPhysicalDisplay]?
    private(set) var disabled: [SavedPhysicalDisplay] = []
    private(set) var mainID: CGDirectDisplayID?
    private(set) var topologyChanged = false
    private var expectedPeers: Set<CGDirectDisplayID> = []
    private var extendedWidth: Int?
    private var retryAfter: ContinuousClock.Instant?
    private(set) var hasSubmittedLayout = false
    private var previousSubmissionFailed = false
    private var pendingWindowFit = false

    func hasNewPeers(_ ids: [CGDirectDisplayID], now: ContinuousClock.Instant = .now) -> Bool {
        guard let original else { return false }
        if let retryAfter, now < retryAfter { return false }
        return ids.contains { id in
            !expectedPeers.contains(id) && !original.contains { $0.displayID == id }
                && !disabled.contains { $0.displayID == id }
        }
    }

    mutating func update(
        main: CGDirectDisplayID, virtual: CGDirectDisplayID, peers: [CGDirectDisplayID], width: Int,
        disablePhysical: Bool, periodic: Bool, now: ContinuousClock.Instant = .now,
        describe: (CGDirectDisplayID) -> SavedPhysicalDisplay,
        disable: ([CGDirectDisplayID]) -> Bool, extend: ([SavedPhysicalDisplay]) -> Bool
    ) -> Outcome {
        let ids = Set(peers)
        let wasManaging = original != nil
        if wasManaging, !previousSubmissionFailed, main == virtual, ids == expectedPeers,
           extendedWidth == nil || extendedWidth == width {
            retryAfter = nil
            if periodic && pendingWindowFit {
                pendingWindowFit = false
                return .confirmed
            }
            return .unchanged
        }
        pendingWindowFit = true
        if let retryAfter, now < retryAfter {
            return previousSubmissionFailed && !hasSubmittedLayout ? .failed : .waiting
        }
        let physical = peers.map(describe)
        if original == nil {
            original = physical
            mainID = physical.first(where: \.isPrimary)?.displayID ?? physical.first?.displayID
        }
        if let original, !ids.isSubset(of: original.map(\.displayID)) {
            topologyChanged = true
            if main != virtual { mainID = main }
        }

        if peers.isEmpty && main == virtual {
            extendedWidth = nil
            expectedPeers = []
        } else if disablePhysical, extendedWidth == nil, !peers.isEmpty, disable(peers) {
            let alreadyDisabled = Set(disabled.map(\.displayID))
            disabled += physical.filter { !alreadyDisabled.contains($0.displayID) }
            expectedPeers = []
        } else if !peers.isEmpty, extend(physical) {
            extendedWidth = width
            expectedPeers = ids
        } else {
            previousSubmissionFailed = true
            retryAfter = now.advanced(by: .seconds(3))
            // A verified Fit is still capturing at the requested size. A temporary
            // refusal to reclaim primary should be retried without dismantling it.
            return hasSubmittedLayout ? .waiting : .failed
        }
        // CGCompleteDisplayConfiguration returns before the main display and active
        // list settle. Confirm on a later sample before asking AX to move windows.
        hasSubmittedLayout = true
        previousSubmissionFailed = false
        retryAfter = now.advanced(by: .seconds(2))
        return .submitted
    }
}

/// Clean-room Swift/ObjC runtime wrapper around macOS `CGVirtualDisplay` to create and resize
/// a Retina virtual display in place so remote sessions match the viewer window's exact aspect ratio.
public final class VirtualDisplayManager: @unchecked Sendable {
    private typealias CGSConfigureDisplayEnabledFn = @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Bool) -> CGError

    private static let maximumLogicalSide = 3840
    private static let maximumPixelSide = 5120

    private static let configureDisplayEnabledFn: CGSConfigureDisplayEnabledFn? = {
        for path in [
            "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics",
            "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
        ] {
            if let handle = dlopen(path, RTLD_LAZY),
               let sym = dlsym(handle, "CGSConfigureDisplayEnabled") {
                return unsafeBitCast(sym, to: CGSConfigureDisplayEnabledFn.self)
            }
        }
        return nil
    }()

    public static var isVirtualDisplayAPIAvailable: Bool {
        guard let descriptorClass = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
              let displayClass = NSClassFromString("CGVirtualDisplay") as? NSObject.Type,
              let _ = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let _ = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type else {
            return false
        }
        let initSel = NSSelectorFromString("initWithDescriptor:")
        let applySel = NSSelectorFromString("applySettings:")
        return descriptorClass.instancesRespond(to: NSSelectorFromString("init"))
            && displayClass.instancesRespond(to: initSel)
            && displayClass.instancesRespond(to: applySel)
    }

    public static var isPhysicalDisplayDisablingAvailable: Bool {
        configureDisplayEnabledFn != nil
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.swiftdesk.virtualdisplay")
    private var activeDisplay: NSObject?
    private var _activeDisplayID: CGDirectDisplayID?
    private var configuredGeometry: VirtualDisplayGeometry?
    private var isolation = PhysicalDisplayIsolation()
    private var terminateObserver: NSObjectProtocol?

    public var activeDisplayID: CGDirectDisplayID? {
        lock.lock()
        defer { lock.unlock() }
        return _activeDisplayID
    }

    public var physicalDisplaysDisabled: Bool {
        lock.withLock { !isolation.disabled.isEmpty }
    }

    public var disabledPhysicalDisplays: [SavedPhysicalDisplay] {
        lock.withLock { isolation.disabled }
    }

    public init() {
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.teardown()
        }
    }

    deinit {
        if let observer = terminateObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        teardown()
    }

    /// Creates a virtual display if none is active, or resizes the active virtual display in place
    /// so desktop windows and ScreenCaptureKit subscriptions remain stable.
    /// Returns the configured geometry, which must be verified against the active display mode.
    public func ensureDisplay(
        widthPoints: Int,
        heightPoints: Int,
        scaleFactor: Double
    ) throws -> VirtualDisplayGeometry {
        let (logicalW, logicalH, scale) = Self.requestedModeSize(
            widthPoints: widthPoints,
            heightPoints: heightPoints,
            scaleFactor: scaleFactor
        )

        guard let descriptorClass = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
              let displayClass = NSClassFromString("CGVirtualDisplay") as? NSObject.Type,
              let settingsClass = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let modeClass = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type else {
            throw VirtualDisplayError.apiUnavailable
        }

        lock.lock()
        defer { lock.unlock() }

        let display: NSObject
        if let existing = activeDisplay {
            display = existing
        } else {
            let descriptor = descriptorClass.init()
            descriptor.setValue("ScreenSwoop Adaptive Display", forKey: "name")
            descriptor.setValue(NSNumber(value: 0x5344), forKey: "vendorID")
            descriptor.setValue(NSNumber(value: 0x0001), forKey: "productID")
            descriptor.setValue(NSNumber(value: 0x0001), forKey: "serialNum")
            descriptor.setValue(NSNumber(value: UInt32(Self.maximumPixelSide)), forKey: "maxPixelsWide")
            descriptor.setValue(NSNumber(value: UInt32(Self.maximumPixelSide)), forKey: "maxPixelsHigh")
            descriptor.setValue(NSValue(size: NSSize(width: 600, height: 340)), forKey: "sizeInMillimeters")
            descriptor.setValue(queue, forKey: "queue")

            let initSel = NSSelectorFromString("initWithDescriptor:")
            guard displayClass.instancesRespond(to: initSel) else {
                throw VirtualDisplayError.apiUnavailable
            }
            // Use ObjC perform on freshly allocated instance via runtime helper.
            guard let created = Self.allocateAndInit(displayClass, selector: initSel, arg: descriptor) else {
                throw VirtualDisplayError.creationFailed
            }
            activeDisplay = created
            display = created
        }

        // Build CGVirtualDisplayMode(width:height:refreshRate:)
        let modeSel = NSSelectorFromString("initWithWidth:height:refreshRate:")
        guard let mode = Self.createMode(modeClass, selector: modeSel, width: UInt32(logicalW), height: UInt32(logicalH), refreshRate: 60.0) else {
            throw VirtualDisplayError.settingsRejected
        }

        let settings = settingsClass.init()
        settings.setValue(NSNumber(value: scale == 2 ? 1 : 0), forKey: "hiDPI")
        settings.setValue([mode], forKey: "modes")

        let applySel = NSSelectorFromString("applySettings:")
        configuredGeometry = nil
        guard display.responds(to: applySel),
              Self.applySettings(display, selector: applySel, settings: settings) else {
            throw VirtualDisplayError.settingsRejected
        }

        let idVal = (display.value(forKey: "displayID") as? NSNumber)?.uint32Value ?? 0
        guard idVal != 0 else {
            throw VirtualDisplayError.creationFailed
        }
        _activeDisplayID = idVal

        let geometry = VirtualDisplayGeometry(
            displayID: idVal,
            logicalWidth: logicalW,
            logicalHeight: logicalH,
            pixelWidth: logicalW * scale,
            pixelHeight: logicalH * scale,
            scaleFactor: Double(scale)
        )
        configuredGeometry = geometry
        return geometry
    }

    static func requestedModeSize(
        widthPoints: Int,
        heightPoints: Int,
        scaleFactor: Double
    ) -> (width: Int, height: Int, scale: Int) {
        let (width, height) = PublicScreenCaptureSource.clampCaptureSize(
            width: max(640, widthPoints),
            height: max(480, heightPoints),
            maxLongestSide: maximumLogicalSide
        )
        // Keep the requested desktop size when its Retina backing store would exceed the descriptor.
        let scale = scaleFactor >= 1.5 && max(width, height) <= maximumPixelSide / 2 ? 2 : 1
        return (width, height, scale)
    }

    private static func geometry(of mode: CGDisplayMode, id: CGDirectDisplayID) -> VirtualDisplayGeometry {
        VirtualDisplayGeometry(
            displayID: id,
            logicalWidth: mode.width,
            logicalHeight: mode.height,
            pixelWidth: mode.pixelWidth,
            pixelHeight: mode.pixelHeight,
            scaleFactor: Double(mode.pixelWidth) / Double(max(1, mode.width))
        )
    }

    /// A delayed display reconfiguration may replace a verified mode without changing its ID.
    func modeNeedingCorrection(for id: CGDirectDisplayID?) -> VirtualDisplayGeometry? {
        guard let id, let requested = lock.withLock({ configuredGeometry }), requested.displayID == id,
              let current = CGDisplayCopyDisplayMode(id), Self.geometry(of: current, id: id) != requested
        else { return nil }
        return requested
    }

    /// WindowServer may replace the preferred mode when the virtual display becomes primary.
    func verifyMode(_ requested: VirtualDisplayGeometry) async throws -> VirtualDisplayGeometry {
        let id = requested.displayID
        let options = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
        return try await Self.waitForMode {
            try self.lock.withLock {
                guard self.configuredGeometry == requested else {
                    throw VirtualDisplayError.modeUnavailable
                }
                guard CGDisplayIsOnline(id) != 0, CGDisplayIsActive(id) != 0 else { return nil }
                return try Self.readOrCorrectMode(
                    requested,
                    current: { CGDisplayCopyDisplayMode(id) },
                    available: { CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode] ?? [] },
                    geometry: { Self.geometry(of: $0, id: id) },
                    select: { mode in
                        guard CGDisplayIsInMirrorSet(id) == 0 else { return false }
                        return CGDisplaySetDisplayMode(id, mode, nil) == .success
                    }
                )
            }
        }
    }

    static func readOrCorrectMode<Mode>(
        _ requested: VirtualDisplayGeometry,
        current: () -> Mode?,
        available: () -> [Mode],
        geometry: (Mode) -> VirtualDisplayGeometry,
        select: (Mode) -> Bool
    ) throws -> VirtualDisplayGeometry? {
        if let current = current().map(geometry), current == requested {
            return current
        }
        for mode in available() where geometry(mode) == requested {
            try Task.checkCancellation()
            if select(mode) { break }
        }
        // Let the next read confirm the actual active mode, regardless of the setter's result.
        return nil
    }

    static func waitForMode(
        attempts: Int = 12,
        pause: () async throws -> Void = { try await Task.sleep(for: .milliseconds(60)) },
        sample: () throws -> VirtualDisplayGeometry?
    ) async throws -> VirtualDisplayGeometry {
        var previous: VirtualDisplayGeometry?
        for attempt in 0..<attempts {
            if attempt > 0 { try await pause() }
            try Task.checkCancellation()
            let current = try sample()
            if let current, current == previous {
                try Task.checkCancellation()
                return current
            }
            previous = current
        }
        throw VirtualDisplayError.modeUnavailable
    }

    var physicalMainID: CGDirectDisplayID? {
        lock.withLock { isolation.mainID }
    }

    var isolatedMode: VirtualDisplayGeometry? {
        lock.withLock { isolation.hasSubmittedLayout ? configuredGeometry : nil }
    }

    func hasNewPhysicalDisplays(for id: CGDirectDisplayID) -> Bool {
        lock.withLock {
            guard _activeDisplayID == id, isolation.hasSubmittedLayout, let active = Self.activeIDs(),
                  active.contains(id) else { return false }
            return isolation.hasNewPeers(active.filter { $0 != id })
        }
    }

    public var hasPromotedPrimary: Bool {
        lock.withLock { isolation.original != nil }
    }

    /// Isolates the desktop to the active virtual display by promoting it to `(0, 0)` and
    /// disabling physical monitors for the duration of the session (`.forSession`, never
    /// `.permanently`). Falls back to shifting physical monitors to the right if macOS rejects
    /// disabling them. Returns `true` when either layout was applied.
    @discardableResult
    public func isolateToVirtualDisplay(
        virtualID: CGDirectDisplayID,
        logicalWidth: Int,
        disablePhysicalDisplays: Bool = true
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return updateIsolationLocked(virtualID, width: logicalWidth, disablePhysical: disablePhysicalDisplays,
                                     periodic: false) != .failed
    }

    func reconcileIsolation(for id: CGDirectDisplayID) -> Bool {
        lock.withLock {
            guard isolation.original != nil, let mode = configuredGeometry, mode.displayID == id else { return false }
            return updateIsolationLocked(id, width: mode.logicalWidth, disablePhysical: true, periodic: true) == .confirmed
        }
    }

    /// Re-enables any disabled physical monitors (in a dedicated enable-only CoreGraphics
    /// transaction, polling until WindowServer brings them active) and then restores their saved
    /// primary/secondary origins in a second transaction before destroying the virtual display.
    public func restorePhysicalDisplayLayout() {
        lock.lock()
        let layout = isolation
        let virtualID = _activeDisplayID
        isolation = PhysicalDisplayIsolation()
        lock.unlock()

        guard let saved = layout.original else { return }

        // Phase 1: Re-enable disabled physical displays ONLY. Mixing CGSConfigureDisplayEnabled
        // and CGConfigureDisplayOrigin on still-disabled displays in one transaction causes
        // WindowServer to reject the entire configuration.
        if !layout.disabled.isEmpty, let configureEnabled = Self.configureDisplayEnabledFn {
            var enableCfg: CGDisplayConfigRef?
            var batchSucceeded = false
            if CGBeginDisplayConfiguration(&enableCfg) == .success, let enableCfg {
                var allCallsOK = true
                for entry in layout.disabled {
                    if configureEnabled(enableCfg, entry.displayID, true) != .success {
                        allCallsOK = false
                    }
                }
                if allCallsOK {
                    batchSucceeded = CGCompleteDisplayConfiguration(enableCfg, .forSession) == .success
                } else {
                    CGCancelDisplayConfiguration(enableCfg)
                }
            }

            if !batchSucceeded {
                // Retry each physical monitor individually so an unplugged/sleeping display
                // cannot block the remaining displays from lighting back up.
                for entry in layout.disabled {
                    var singleCfg: CGDisplayConfigRef?
                    if CGBeginDisplayConfiguration(&singleCfg) == .success, let singleCfg {
                        if configureEnabled(singleCfg, entry.displayID, true) == .success {
                            _ = CGCompleteDisplayConfiguration(singleCfg, .forSession)
                        } else {
                            CGCancelDisplayConfiguration(singleCfg)
                        }
                    }
                }
            }

            // Wait for WindowServer to bring physical displays active before restoring origins
            // or tearing down the virtual display.
            let deadline = Date().addingTimeInterval(1.5)
            while Date() < deadline {
                if layout.disabled.allSatisfy({ CGDisplayIsActive($0.displayID) != 0 }) {
                    break
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
        }

        // If another monitor woke up, the two snapshots may each have a physical
        // main at (0, 0). Detaching the virtual display restores the system's layout.
        guard !saved.isEmpty, !layout.topologyChanged, let live = Self.activeIDs(),
              Set(live.filter { $0 != virtualID }).isSubset(of: saved.map(\.displayID)) else { return }
        // Phase 2: Restore exact saved multi-monitor origins on now-active physical displays.
        var originCfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&originCfg) == .success, let originCfg else { return }
        for entry in saved {
            guard CGDisplayIsActive(entry.displayID) != 0 else { continue }
            CGConfigureDisplayOrigin(
                originCfg,
                entry.displayID,
                Int32(entry.origin.x.rounded()),
                Int32(entry.origin.y.rounded())
            )
        }
        if let virtualID, CGDisplayIsActive(virtualID) != 0 {
            let vBounds = CGDisplayBounds(virtualID)
            let offsetX = Int32(-max(1920.0, vBounds.width).rounded())
            CGConfigureDisplayOrigin(originCfg, virtualID, offsetX, 0)
        }
        _ = CGCompleteDisplayConfiguration(originCfg, .forSession)
    }

    public func teardown() {
        restorePhysicalDisplayLayout()
        lock.lock()
        activeDisplay = nil
        _activeDisplayID = nil
        configuredGeometry = nil
        lock.unlock()
    }

    private static func activeIDs() -> [CGDirectDisplayID]? {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return nil }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return nil }
        return Array(ids.prefix(Int(count)))
    }

    private func updateIsolationLocked(
        _ virtualID: CGDirectDisplayID, width: Int, disablePhysical: Bool, periodic: Bool
    ) -> PhysicalDisplayIsolation.Outcome {
        guard virtualID == _activeDisplayID, CGDisplayIsOnline(virtualID) != 0,
              let active = Self.activeIDs(), active.contains(virtualID) else { return .failed }
        let main = CGMainDisplayID()
        return isolation.update(
            main: main, virtual: virtualID, peers: active.filter { $0 != virtualID }, width: width,
            disablePhysical: disablePhysical, periodic: periodic,
            describe: { id in
                let bounds = CGDisplayBounds(id)
                let mode = CGDisplayCopyDisplayMode(id)
                let pixels = mode?.pixelWidth ?? max(64, Int(bounds.width))
                return SavedPhysicalDisplay(
                    displayID: id, origin: bounds.origin, pixelWidth: pixels,
                    pixelHeight: mode?.pixelHeight ?? max(64, Int(bounds.height)),
                    scaleFactor: bounds.width > 0 ? max(1, Double(pixels) / bounds.width) : 2,
                    isPrimary: id == main
                )
            },
            disable: { Self.disableDisplays($0, promoting: virtualID) },
            extend: { Self.extendDisplays($0, promoting: virtualID, width: width) }
        )
    }

    private static func disableDisplays(_ peers: [CGDirectDisplayID], promoting virtualID: CGDirectDisplayID) -> Bool {
        guard let setEnabled = configureDisplayEnabledFn else { return false }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
        guard CGConfigureDisplayOrigin(config, virtualID, 0, 0) == .success,
              peers.allSatisfy({ setEnabled(config, $0, false) == .success }) else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        return CGCompleteDisplayConfiguration(config, .forSession) == .success
    }

    private static func extendDisplays(_ peers: [SavedPhysicalDisplay], promoting virtualID: CGDirectDisplayID,
                                       width: Int) -> Bool {
        guard let minX = peers.map({ $0.origin.x }).min() else { return false }
        let shift = Double(width) - minX
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
        guard CGConfigureDisplayOrigin(config, virtualID, 0, 0) == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        for peer in peers {
            let x = Int32((peer.origin.x + shift).rounded())
            let y = Int32(peer.origin.y.rounded())
            guard CGConfigureDisplayOrigin(config, peer.displayID, x, y) == .success else {
                CGCancelDisplayConfiguration(config)
                return false
            }
        }
        return CGCompleteDisplayConfiguration(config, .forSession) == .success
    }

    // MARK: - Safe Typed ObjC Runtime Invokers

    private static func allocateAndInit(
        _ cls: AnyClass,
        selector: Selector,
        arg: NSObject
    ) -> NSObject? {
        typealias AllocFn = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>?
        typealias InitFn = @convention(c) (Unmanaged<AnyObject>, Selector, NSObject) -> Unmanaged<AnyObject>?

        let allocSel = NSSelectorFromString("alloc")
        guard let allocIMP = class_getMethodImplementation(object_getClass(cls), allocSel),
              let initIMP = class_getMethodImplementation(cls, selector) else {
            return nil
        }
        let allocFn = unsafeBitCast(allocIMP, to: AllocFn.self)
        let initFn = unsafeBitCast(initIMP, to: InitFn.self)
        guard let rawObj = allocFn(cls, allocSel) else { return nil }
        guard let initialized = initFn(rawObj, selector, arg) else { return nil }
        return initialized.takeRetainedValue() as? NSObject
    }

    private static func createMode(
        _ cls: AnyClass,
        selector: Selector,
        width: UInt32,
        height: UInt32,
        refreshRate: Double
    ) -> NSObject? {
        typealias AllocFn = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>?
        typealias InitModeFn = @convention(c) (Unmanaged<AnyObject>, Selector, UInt32, UInt32, Double) -> Unmanaged<AnyObject>?

        let allocSel = NSSelectorFromString("alloc")
        guard let allocIMP = class_getMethodImplementation(object_getClass(cls), allocSel),
              let initIMP = class_getMethodImplementation(cls, selector) else {
            return nil
        }
        let allocFn = unsafeBitCast(allocIMP, to: AllocFn.self)
        let initFn = unsafeBitCast(initIMP, to: InitModeFn.self)
        guard let rawObj = allocFn(cls, allocSel) else { return nil }
        guard let initialized = initFn(rawObj, selector, width, height, refreshRate) else { return nil }
        return initialized.takeRetainedValue() as? NSObject
    }

    private static func applySettings(
        _ target: NSObject,
        selector: Selector,
        settings: NSObject
    ) -> Bool {
        typealias ApplyFn = @convention(c) (AnyObject, Selector, NSObject) -> ObjCBool
        guard let imp = class_getMethodImplementation(type(of: target), selector) else {
            return false
        }
        let fn = unsafeBitCast(imp, to: ApplyFn.self)
        return fn(target, selector, settings).boolValue
    }
}
#endif
