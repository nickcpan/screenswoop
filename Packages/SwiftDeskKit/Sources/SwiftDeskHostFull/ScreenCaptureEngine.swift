// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

#if os(macOS)
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
@preconcurrency import ScreenCaptureKit
import SwiftDeskCore
import SwiftDeskHostCore

/// Full macOS capture engine composing `PublicScreenCaptureSource` with `VirtualDisplayManager`,
/// `WindowRelocator`, and `LockScreenController` for adaptive Retina virtual displays and
/// physical-display management.
///
/// Isolated inside `SwiftDeskHostFull` and never compiled into App Store or Mobile targets.
public final class ScreenCaptureEngine: HostFrameSource, @unchecked Sendable {
    private let stateLock = NSLock()
    private let publicCapture = PublicScreenCaptureSource()
    private let virtualDisplayManager = VirtualDisplayManager()
    private let windowRelocator = WindowRelocator()

    public var onDeferredResize: (@Sendable (ViewportResizeRequest) -> Void)?
    private var previousPhysicalDisplay: CGDirectDisplayID?
    private var pendingResizeWhileLocked: ViewportResizeRequest?
    private var unlockMonitorTask: Task<Void, Never>?
    private let displayChanges = DisplayChangeGate()

    public var onActiveDisplayChanged: (@Sendable (CGDirectDisplayID) -> Void)? {
        get { publicCapture.onActiveDisplayChanged }
        set { publicCapture.onActiveDisplayChanged = newValue }
    }

    public init() {}

    public static func isScreenLocked() -> Bool {
        LockScreenController.isScreenLocked()
    }

    public static func isScreenLocked(in session: [String: Any]) -> Bool {
        LockScreenController.isScreenLocked(in: session)
    }

    public static func lockScreen() {
        LockScreenController.lockScreen()
    }

    public static func hasScreenRecordingPermission() -> Bool {
        PublicScreenCaptureSource.hasScreenRecordingPermission()
    }

    @discardableResult
    public static func requestScreenRecordingPermission() -> Bool {
        PublicScreenCaptureSource.requestScreenRecordingPermission()
    }

    public func availableDisplays() async -> [DisplayDescriptor] {
        PublicScreenCaptureSource.wakeDisplaysIfNeeded()
        let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        // Waking the monitors can change the main display while ScreenCaptureKit is enumerating.
        let mainID = virtualDisplayManager.physicalMainID ?? CGMainDisplayID()
        let active = publicCapture.activeDisplayID ?? mainID
        let virtualID = virtualDisplayManager.activeDisplayID
        let locked = Self.isScreenLocked()

        func showsLockScreen(_ id: CGDirectDisplayID) -> Bool? {
            // A main-display handover must never be interpreted as an unlock by the input client.
            guard locked, id == active else { return nil }
            return true
        }

        if let content, !content.displays.isEmpty,
           !locked || content.displays.contains(where: { $0.displayID == active }) {
            let disabledPhysical = virtualDisplayManager.disabledPhysicalDisplays
            var descriptors: [DisplayDescriptor] = []

            let ordered = content.displays.sorted { lhs, rhs in
                func rank(_ id: UInt32) -> (Int, UInt32) {
                    (id == mainID ? 0 : id == virtualID ? 2 : 1, id)
                }
                return rank(lhs.displayID) < rank(rhs.displayID)
            }
            let liveIDs = Set(ordered.map(\.displayID))

            let sortedDisabled = disabledPhysical
                .filter { !liveIDs.contains($0.displayID) }
                .sorted { lhs, rhs in
                    (lhs.isPrimary ? 0 : 1, lhs.displayID) < (rhs.isPrimary ? 0 : 1, rhs.displayID)
                }

            var physicalIndex = 0
            for phys in sortedDisabled {
                physicalIndex += 1
                let (pixelW, pixelH) = PublicScreenCaptureSource.clampCaptureSize(width: phys.pixelWidth, height: phys.pixelHeight)
                descriptors.append(DisplayDescriptor(
                    id: phys.displayID,
                    name: "Display \(physicalIndex)",
                    width: pixelW,
                    height: pixelH,
                    scaleFactor: max(1.0, phys.scaleFactor),
                    isVirtual: false,
                    isPrimary: phys.isPrimary,
                    isActive: false,
                    isDisabled: true
                ))
            }

            for scDisplay in ordered {
                let mode = CGDisplayCopyDisplayMode(scDisplay.displayID)
                let rawW = mode?.pixelWidth ?? scDisplay.width
                let rawH = mode?.pixelHeight ?? scDisplay.height
                let isVirtual = (virtualID != nil && scDisplay.displayID == virtualID)
                // Fit reports the actual desktop mode, independently of video downsampling.
                let (pixelW, pixelH) = isVirtual ? (rawW, rawH)
                    : PublicScreenCaptureSource.clampCaptureSize(width: rawW, height: rawH)
                let points = isVirtual ? mode?.width ?? scDisplay.width : scDisplay.width
                let scale = points > 0 ? Double(pixelW) / Double(points) : 2.0
                let name: String
                if isVirtual {
                    name = "ScreenSwoop Adaptive Display"
                } else {
                    physicalIndex += 1
                    name = "Display \(physicalIndex)"
                }
                descriptors.append(DisplayDescriptor(
                    id: scDisplay.displayID,
                    name: name,
                    width: pixelW,
                    height: pixelH,
                    scaleFactor: max(1.0, scale),
                    isVirtual: isVirtual,
                    isPrimary: scDisplay.displayID == mainID,
                    isActive: scDisplay.displayID == active,
                    showsLockScreen: showsLockScreen(scDisplay.displayID)
                ))
            }
            return descriptors
        }

        return Self.activeDisplays().enumerated().map { idx, id in
            let bounds = CGDisplayBounds(id)
            let mode = CGDisplayCopyDisplayMode(id)
            let rawW = mode?.pixelWidth ?? Int(bounds.width)
            let rawH = mode?.pixelHeight ?? Int(bounds.height)
            let isVirtual = (virtualID != nil && id == virtualID)
            let (pixelW, pixelH) = isVirtual ? (rawW, rawH)
                : PublicScreenCaptureSource.clampCaptureSize(width: rawW, height: rawH)
            let scale = bounds.width > 0 ? Double(pixelW) / Double(bounds.width) : 2.0
            return DisplayDescriptor(
                id: id,
                name: isVirtual ? "ScreenSwoop Adaptive Display" : "Display \(idx + 1)",
                width: pixelW,
                height: pixelH,
                scaleFactor: max(1.0, scale),
                isVirtual: isVirtual,
                isPrimary: id == mainID,
                isActive: id == active,
                showsLockScreen: showsLockScreen(id)
            )
        }
    }

    private static func activeDisplays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    public func start(
        displayID: UInt32?,
        targetFPS: Int,
        audioEnabled: Bool,
        onVideoFrame: @escaping @Sendable (CVPixelBuffer, CMTime, UInt16) -> Void,
        onAudioPCM: @escaping @Sendable ([Float], UInt64) -> Void
    ) async throws {
        await displayChanges.acquire()
        defer { displayChanges.release() }
        try Task.checkCancellation()
        await stop()
        try publicCapture.configureSession(targetFPS: targetFPS, audioEnabled: audioEnabled,
                                           onVideoFrame: onVideoFrame, onAudioPCM: onAudioPCM)
        try await Self.retryCapture {
            // The handshake display may have disappeared before the first stream starts.
            let target = Self.captureTarget(locked: Self.isScreenLocked(), active: displayID,
                online: displayID.map { CGDisplayIsActive($0) != 0 } ?? false, main: CGMainDisplayID())
            try await self.publicCapture.startCaptureStream(displayID: target)
        }
    }

    public func selectPhysicalDisplay(_ id: UInt32) async throws {
        await displayChanges.acquire()
        defer { displayChanges.release() }
        try Task.checkCancellation()
        try await switchToPhysicalDisplay(id)
    }

    private func switchToPhysicalDisplay(_ id: UInt32) async throws {
        let target = id == 0 || Self.isScreenLocked() ? (virtualDisplayManager.physicalMainID ?? CGMainDisplayID()) : id
        let wasDisabled = virtualDisplayManager.physicalDisplaysDisabled
        let isKnownDisabled = virtualDisplayManager.disabledPhysicalDisplays.contains { $0.displayID == target }
        guard target != virtualDisplayManager.activeDisplayID,
              (CGDisplayIsActive(target) != 0 || isKnownDisabled) else {
            throw ScreenCaptureError.noDisplayAvailable
        }
        if !Self.isScreenLocked() { cancelDeferredResize() }

        if wasDisabled {
            virtualDisplayManager.restorePhysicalDisplayLayout()
            try? await Task.sleep(for: .milliseconds(250))
        }
        do {
            try await publicCapture.startCaptureStream(displayID: target, waitForRequestedDisplay: wasDisabled)
        } catch {
            if virtualDisplayManager.activeDisplayID != nil {
                await rollbackVirtualDisplay()
            }
            throw error
        }
        await restorePhysicalDesktop()
    }

    /// Only the serialized display worker performs recovery. A quiet, static desktop is healthy.
    func reconcileCapture(locked: Bool, reportedDisplays: [DisplayDescriptor]) async throws -> Bool {
        guard displayChanges.tryAcquire() else { return false }
        defer { displayChanges.release() }
        let active = publicCapture.activeDisplayID
        let interruption = try await publicCapture.resolvedInterruption()
        if let interruption, !PublicScreenCaptureSource.canRetry(interruption) { throw interruption }
        let main = locked ? virtualDisplayManager.physicalMainID ?? CGMainDisplayID() : nil
        let metrics = publicCapture.currentCaptureMetrics
        let modeChanged = locked && active.flatMap { CGDisplayCopyDisplayMode($0) }.map { mode in
            let size = PublicScreenCaptureSource.clampCaptureSize(width: mode.pixelWidth, height: mode.pixelHeight)
            return size != (metrics.width, metrics.height)
        } == true
        let online = active.map { CGDisplayIsActive($0) != 0 } ?? false
        if !Self.needsRebind(active: active, loginDisplay: main, online: online,
                             interrupted: interruption != nil, modeChanged: modeChanged) {
            let reported = reportedDisplays.first { $0.isActive == true }
            if !locked {
                if let requested = virtualDisplayManager.modeNeedingCorrection(for: active) {
                    do {
                        let corrected = try await virtualDisplayManager.verifyMode(requested)
                        try await publicCapture.startCaptureStream(displayID: corrected.displayID,
                            waitForRequestedDisplay: true, expectedMode: corrected)
                    } catch {
                        guard !Task.isCancelled, await rollbackVirtualDisplay() else { throw error }
                    }
                    return true
                }
                return reported?.id != active
            }
            return reported?.id != main || reported?.isPrimary != true ||
                reported?.width != metrics.width || reported?.height != metrics.height ||
                Set(Self.activeDisplays()) != Set(reportedDisplays.map(\.id))
        }

        // A removed display can leave an SCStream that accepts updates but never sends another
        // frame. Retire it before rebinding, even if the replacement has the same display ID.
        await publicCapture.stop()
        try await Self.retryCapture {
            if Self.isScreenLocked() {
                try await self.switchToPhysicalDisplay(0)
            } else {
                let id = Self.captureTarget(locked: false, active: active,
                    online: active.map { CGDisplayIsActive($0) != 0 } ?? false, main: CGMainDisplayID())
                try await self.publicCapture.startCaptureStream(displayID: id)
            }
        }
        return true
    }

    static func needsRebind(active: UInt32?, loginDisplay: UInt32?, online: Bool,
                            interrupted: Bool, modeChanged: Bool) -> Bool {
        guard let active, online, !interrupted, !modeChanged else { return true }
        return loginDisplay.map { active != $0 } ?? false
    }

    static func captureTarget(locked: Bool, active: UInt32?, online: Bool, main: UInt32) -> UInt32 {
        if !locked, online, let active { return active }
        return main
    }

    static func retryCapture(attempts: Int = 24,
                             pause: () async throws -> Void = { try await Task.sleep(for: .milliseconds(250)) },
                             bind: () async throws -> Void) async throws {
        for attempt in 0..<attempts {
            try Task.checkCancellation()
            do {
                try await bind()
                return
            } catch {
                guard attempt + 1 < attempts, PublicScreenCaptureSource.canRetry(error) else { throw error }
                try await pause()
            }
        }
    }

    public func resizeViewport(_ request: ViewportResizeRequest) async -> ViewportResizeAck {
        await displayChanges.acquire()
        defer { displayChanges.release() }
        guard !Task.isCancelled, VirtualDisplayManager.isVirtualDisplayAPIAvailable else {
            return ViewportResizeAck(
                requestID: request.requestID,
                accepted: false,
                actualWidth: 0,
                actualHeight: 0,
                actualScaleFactor: request.scaleFactor,
                errorMessage: Task.isCancelled ? nil : VirtualDisplayError.apiUnavailable.localizedDescription
            )
        }

        if Self.isScreenLocked() {
            try? await switchToPhysicalDisplay(0)
            let metrics = publicCapture.currentCaptureMetrics
            stateLock.withLock {
                self.pendingResizeWhileLocked = request
            }
            startUnlockWatcherIfNeeded()
            return ViewportResizeAck(
                requestID: request.requestID,
                accepted: true,
                actualWidth: metrics.width,
                actualHeight: metrics.height,
                actualScaleFactor: metrics.scaleFactor
            )
        }

        stateLock.withLock { self.pendingResizeWhileLocked = nil }
        return await applyVirtualDisplayResize(request)
    }

    private func applyVirtualDisplayResize(_ request: ViewportResizeRequest) async -> ViewportResizeAck {
        if previousPhysicalDisplay == nil {
            previousPhysicalDisplay = publicCapture.activeDisplayID ?? CGMainDisplayID()
        }
        do {
            let requested = try virtualDisplayManager.ensureDisplay(
                widthPoints: request.widthPoints,
                heightPoints: request.heightPoints,
                scaleFactor: request.scaleFactor
            )
            let result = try await virtualDisplayManager.verifyMode(requested)
            try await publicCapture.startCaptureStream(displayID: result.displayID, waitForRequestedDisplay: true,
                                                       expectedMode: result)

            let initialFit = !virtualDisplayManager.hasPromotedPrimary
            if initialFit {
                await windowRelocator.snapshotOriginalFrames(excluding: result.displayID)
            }
            guard virtualDisplayManager.isolateToVirtualDisplay(
                virtualID: result.displayID,
                logicalWidth: result.logicalWidth,
                disablePhysicalDisplays: true
            ) else { throw VirtualDisplayError.settingsRejected }
            try await Task.sleep(for: .milliseconds(180))
            _ = try await virtualDisplayManager.verifyMode(requested)
            await windowRelocator.relocateWindows(to: result.displayID, initialFit: initialFit)
            let actual = try await virtualDisplayManager.verifyMode(requested)

            return ViewportResizeAck(
                requestID: request.requestID,
                accepted: true,
                actualWidth: actual.pixelWidth,
                actualHeight: actual.pixelHeight,
                actualScaleFactor: actual.scaleFactor
            )
        } catch {
            let resumed = await rollbackVirtualDisplay()
            let detail = resumed ? error.localizedDescription :
                "Could not resume capture on a physical display. Reconnect to the Mac."
            return ViewportResizeAck(
                requestID: request.requestID,
                accepted: false,
                actualWidth: 0,
                actualHeight: 0,
                actualScaleFactor: request.scaleFactor,
                errorMessage: detail
            )
        }
    }

    private func startUnlockWatcherIfNeeded() {
        let alreadyRunning = stateLock.withLock { unlockMonitorTask != nil }
        guard !alreadyRunning else { return }
        let task = Task<Void, Never> { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self else { return }
                if Task.isCancelled { return }
                if !Self.isScreenLocked() {
                    let pending = self.stateLock.withLock { () -> ViewportResizeRequest? in
                        let req = self.pendingResizeWhileLocked
                        self.pendingResizeWhileLocked = nil
                        self.unlockMonitorTask = nil
                        return req
                    }
                    if let pending {
                        self.onDeferredResize?(pending)
                    }
                    return
                }
            }
        }
        stateLock.withLock { unlockMonitorTask = task }
    }

    public func updateTargetFPS(_ fps: Int) async {
        await displayChanges.acquire()
        defer { displayChanges.release() }
        guard !Task.isCancelled else { return }
        await publicCapture.updateTargetFPS(fps)
    }

    public func reemitLastFrame() {
        publicCapture.reemitLastFrame()
    }

    private func cancelDeferredResize() {
        let watcher = stateLock.withLock { () -> Task<Void, Never>? in
            let w = unlockMonitorTask
            unlockMonitorTask = nil
            pendingResizeWhileLocked = nil
            return w
        }
        watcher?.cancel()
    }

    public func stop() async {
        cancelDeferredResize()
        await publicCapture.stop()
        await restorePhysicalDesktop()
    }

    // SCStream may have accepted a new filter but rejected its configuration.
    // Stop it before tearing down its display, then rebuild the stream with the
    // existing media callbacks. A successful start also rebinds the input injector.
    @discardableResult
    private func rollbackVirtualDisplay() async -> Bool {
        let previous = previousPhysicalDisplay
        let primary = virtualDisplayManager.physicalMainID
        return await Self.recoverCapture(
            stopStream: { await self.publicCapture.stop() },
            restoreDesktop: { await self.restorePhysicalDesktop() },
            candidates: { [previous, primary, CGMainDisplayID()].compactMap { $0 } },
            bind: { try await self.publicCapture.startCaptureStream(displayID: $0, waitForRequestedDisplay: true) }
        )
    }

    static func recoverCapture(
        stopStream: () async -> Void, restoreDesktop: () async -> Void,
        candidates: () -> [CGDirectDisplayID], bind: (CGDirectDisplayID) async throws -> Void
    ) async -> Bool {
        await stopStream()
        await restoreDesktop()
        var attempted = Set<CGDirectDisplayID>()
        for id in candidates() where id != 0 && attempted.insert(id).inserted {
            do {
                try await bind(id)
                return true
            } catch { continue }
        }
        await stopStream()
        return false
    }

    private func restorePhysicalDesktop() async {
        previousPhysicalDisplay = nil
        if virtualDisplayManager.activeDisplayID != nil {
            let wasDisabled = virtualDisplayManager.physicalDisplaysDisabled
            virtualDisplayManager.restorePhysicalDisplayLayout()
            try? await Task.sleep(nanoseconds: wasDisabled ? 350_000_000 : 150_000_000)
            await windowRelocator.restoreWindows()
        }
        // Creation can fail after allocating the object but before assigning its ID.
        virtualDisplayManager.teardown()
    }
}

/// Sessions have individual display workers but share a single SCStream. A change owns it
/// across suspension points. Periodic checks can skip a busy tick instead of queueing.
final class DisplayChangeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func tryAcquire() -> Bool {
        lock.withLock {
            guard !busy else { return false }
            busy = true
            return true
        }
    }

    func acquire() async {
        await withCheckedContinuation { continuation in
            let granted = lock.withLock {
                if busy {
                    waiters.append(continuation)
                    return false
                }
                busy = true
                return true
            }
            if granted { continuation.resume() }
        }
    }

    func release() {
        let next = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            if !waiters.isEmpty { return waiters.removeFirst() }
            busy = false
            return nil
        }
        next?.resume()
    }
}
#endif
