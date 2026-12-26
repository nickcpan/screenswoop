// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

#if os(macOS)
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import OSLog

/// Clean-room macOS window relocator using public `ApplicationServices` (`AXUIElement`) APIs.
///
/// When a remote session activates an adaptive virtual display, running application windows on
/// physical monitors are moved and fitted cleanly into the virtual display's usable bounds, while
/// preserving their original frames so they are restored automatically when the session ends.
public final class WindowRelocator: @unchecked Sendable {
    private static let log = Logger(subsystem: "xyz.pan1c.remote", category: "AdaptiveDisplay")
    private struct DisplayLocation {
        let id: CGDirectDisplayID
        let bounds: CGRect
    }

    private struct TrackedWindow {
        let element: AXUIElement
        let pid: pid_t
        let originalFrame: CGRect
        let source: DisplayLocation?
    }

    private let workQueue = DispatchQueue(label: "com.swiftdesk.window.relocator", qos: .userInitiated)
    // Both the snapshot and the verification revision are confined to workQueue.
    private var tracked: [TrackedWindow] = []
    private var layoutRevision = 0

    public init() {}

    /// Captures the true physical-display frames of all open regular-app windows BEFORE the virtual
    /// display is promoted to Main Display `(0, 0)`, so disconnect restoration returns every window
    /// to its exact pixel-accurate physical coordinates.
    public func snapshotOriginalFrames(excluding virtualDisplayID: CGDirectDisplayID) async {
        await runWithTimeout(seconds: 2.0) { [weak self] in
            self?.snapshotOriginalFramesSync(excluding: virtualDisplayID)
        }
    }

    /// Relocates visible regular-app windows onto `targetDisplayID`, clamping oversized windows to
    /// fit cleanly inside the display's usable area (below the menu bar).
    public func relocateWindows(to targetDisplayID: CGDirectDisplayID, initialFit: Bool = false) async {
        // CoreGraphics may accept a promotion while the old monitor is still main.
        guard let bounds = await Self.waitForPromotion(sample: { Self.primaryBounds(for: targetDisplayID) }) else { return }
        let usable = await Self.usableBounds(for: targetDisplayID, display: bounds)
        await runWithTimeout(seconds: 2.0) { [weak self] in
            self?.relocateWindowsSync(to: targetDisplayID, bounds: bounds, usable: usable, initialFit: initialFit)
        }
    }

    /// Restores windows once the physical desktop has its final arrangement.
    public func restoreWindows() async {
        await runWithTimeout(seconds: 2.0) { [weak self] in
            self?.restoreWindowsSync()
        }
    }

    /// Runs an AX operation on `workQueue` with a hard deadline so a hung third-party app can
    /// never block session start, disconnect, or physical display restoration.
    private func runWithTimeout(seconds: Double, _ body: @escaping @Sendable () -> Void) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            final class ResumeGate: @unchecked Sendable {
                private let lock = NSLock()
                private var resumed = false
                private let continuation: CheckedContinuation<Void, Never>
                init(_ continuation: CheckedContinuation<Void, Never>) { self.continuation = continuation }
                func complete() {
                    let shouldResume = lock.withLock { () -> Bool in
                        if resumed { return false }
                        resumed = true
                        return true
                    }
                    if shouldResume { continuation.resume() }
                }
            }

            let gate = ResumeGate(continuation)
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
            timer.schedule(deadline: .now() + seconds)
            timer.setEventHandler {
                timer.cancel()
                gate.complete()
            }
            timer.resume()

            workQueue.async {
                body()
                timer.cancel()
                gate.complete()
            }
        }
    }

    /// Computes a clean destination frame inside `targetUsableBounds` that preserves the window's
    /// relative placement within its source display while clamping size and edges inside the viewport.
    public static func computeRelocatedFrame(
        windowFrame: CGRect,
        sourceDisplayBounds: CGRect?,
        targetUsableBounds: CGRect,
        originalFrame: CGRect? = nil
    ) -> CGRect {
        // Map each window's available travel so wide windows keep distinct
        // positions even when the available space is much smaller.
        let reference = originalFrame ?? windowFrame
        let size = CGSize(width: min(max(120, windowFrame.width), targetUsableBounds.width),
                          height: min(max(100, windowFrame.height), targetUsableBounds.height))
        var x: CGFloat = 0.5
        var y: CGFloat = 0.5
        if let src = sourceDisplayBounds {
            if src.width > reference.width {
                x = (reference.minX - src.minX) / (src.width - reference.width)
            }
            if src.height > reference.height {
                y = (reference.minY - src.minY) / (src.height - reference.height)
            }
        }
        let origin = CGPoint(x: (targetUsableBounds.minX + x * (targetUsableBounds.width - size.width)).rounded(),
                             y: (targetUsableBounds.minY + y * (targetUsableBounds.height - size.height)).rounded())
        return CGRect(origin: fittedOrigin(origin, size: size, usable: targetUsableBounds), size: size)
    }

    @MainActor
    private static func usableBounds(for id: CGDirectDisplayID, display: CGRect) -> CGRect {
        let screen = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
        }
        return usableBounds(display: display, screen: screen?.frame, visible: screen?.visibleFrame)
    }

    // A newly awakened monitor can move the virtual display to a negative origin
    // before the capture stream notices. Never move windows into that stale layout.
    private static func primaryBounds(for id: CGDirectDisplayID) -> CGRect? {
        let bounds = CGDisplayBounds(id)
        guard CGMainDisplayID() == id, bounds.origin == .zero,
              bounds.width > 200, bounds.height > 200 else { return nil }
        return bounds
    }

    static func waitForPromotion(
        sample: () -> CGRect?,
        pause: () async throws -> Void = { try await Task.sleep(for: .milliseconds(100)) }
    ) async -> CGRect? {
        for attempt in 0..<12 {
            if attempt > 0 {
                do { try await pause() } catch { return nil }
            }
            guard !Task.isCancelled else { return nil }
            if let bounds = sample() { return bounds }
        }
        return nil
    }

    static func usableBounds(display: CGRect, screen: CGRect?, visible: CGRect?) -> CGRect {
        // AppKit measures from the bottom left. AX and CG use the top left. Convert
        // the screen-local insets so a side Dock and nonzero display origins both work.
        if let screen, let visible, screen.size == display.size, screen.contains(visible),
           visible.width > 200, visible.height > 200 {
            return CGRect(x: display.minX + visible.minX - screen.minX,
                          y: display.minY + screen.maxY - visible.maxY,
                          width: visible.width, height: visible.height)
        }
        // AppKit can still be publishing the new screen during a mode change.
        let bottom: CGFloat = display.height > 600 ? 64 : 12
        return CGRect(x: display.minX + 8, y: display.minY + 34,
                      width: display.width - 16, height: display.height - 34 - bottom)
    }

    static func fittedFrame(_ frame: CGRect, usable: CGRect, source: CGRect? = nil,
                            original: CGRect? = nil) -> CGRect? {
        guard !usable.contains(frame) else { return nil }
        // WindowServer may have pushed several windows to the same offscreen
        // position. Use their pre-switch locations, keeping their current sizes.
        if let source {
            return computeRelocatedFrame(
                windowFrame: frame, sourceDisplayBounds: source,
                targetUsableBounds: usable, originalFrame: original
            )
        }
        // On subsequent resizes, correct only the overflowing edges.
        let size = CGSize(width: min(frame.width, usable.width), height: min(frame.height, usable.height))
        return CGRect(origin: fittedOrigin(frame.origin, size: size, usable: usable), size: size)
    }

    static func fittedOrigin(_ origin: CGPoint, size: CGSize, usable: CGRect) -> CGPoint {
        // Keep the title bar reachable even when the app enforces a larger minimum size.
        CGPoint(x: max(usable.minX, min(origin.x, usable.maxX - size.width)),
                y: max(usable.minY, min(origin.y, usable.maxY - size.height)))
    }

    // MARK: - Private

    private func snapshotOriginalFramesSync(excluding virtualDisplayID: CGDirectDisplayID) {
        guard AXIsProcessTrusted() else { return }
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let virtualBounds = CGDisplayBounds(virtualDisplayID)
        let displays = Self.activeDisplayBounds()
        let apps = NSWorkspace.shared.runningApplications.filter {
            // Never call AXUIElement on our own process from a background queue: AppKit
            // short-circuits in-process AX setters onto NSWindow on the caller thread,
            // deadlocking NSWMWindowCoordinator.
            $0.activationPolicy == .regular && !$0.isTerminated && $0.processIdentifier != selfPID
        }
        for app in apps {
            let pid = app.processIdentifier
            let axApp = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(axApp, 0.25)

            var windowsRef: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef)
            guard err == .success, let windows = windowsRef as? [AXUIElement] else { continue }

            for window in windows {
                guard Self.isRelocatableWindow(window),
                      let frame = Self.readFrame(of: window),
                      frame.width >= 80, frame.height >= 60 else { continue }
                let center = CGPoint(x: frame.midX, y: frame.midY)
                if virtualBounds.width > 0 && virtualBounds.height > 0 && virtualBounds.contains(center) {
                    continue
                }
                recordOriginalFrameIfNeeded(element: window, pid: pid, frame: frame,
                                            source: displays.first { $0.bounds.contains(center) })
            }
        }
    }

    private func relocateWindowsSync(to targetDisplayID: CGDirectDisplayID, bounds: CGRect,
                                     usable: CGRect, initialFit: Bool) {
        layoutRevision += 1
        guard AXIsProcessTrusted() else { return }
        if initialFit {
            verifyAfterDisplayChange(targetDisplayID, size: bounds.size, revision: layoutRevision)
        }
        guard Self.primaryBounds(for: targetDisplayID) == bounds else { return }
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let allDisplayBounds = Self.activeDisplayBounds()
        var eligible = 0
        var adjusted = 0
        let apps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated && $0.processIdentifier != selfPID
        }

        for app in apps {
            let pid = app.processIdentifier
            let axApp = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(axApp, 0.25)

            var windowsRef: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef)
            guard err == .success, let windows = windowsRef as? [AXUIElement] else { continue }

            for window in windows {
                guard Self.isRelocatableWindow(window),
                      let frame = Self.readFrame(of: window),
                      frame.width >= 80, frame.height >= 60 else { continue }

                eligible += 1
                guard !usable.contains(frame) else { continue }
                let center = CGPoint(x: frame.midX, y: frame.midY)
                let saved = initialFit ? tracked.first { $0.pid == pid && CFEqual($0.element, window) } : nil
                var source = saved?.source
                if !bounds.contains(center), saved == nil {
                    source = allDisplayBounds.first { $0.bounds.contains(center) }
                    recordOriginalFrameIfNeeded(element: window, pid: pid, frame: frame, source: source)
                }
                guard let dest = Self.fittedFrame(frame, usable: usable, source: source?.bounds,
                                                  original: saved?.originalFrame) else { continue }
                guard Self.primaryBounds(for: targetDisplayID) == bounds else { return }
                Self.applyFrame(dest, to: window, currentSize: frame.size, usable: usable)
                adjusted += 1
            }
        }
        if initialFit {
            Self.log.notice("Window placement on display \(targetDisplayID): checked \(eligible), requested adjustment for \(adjusted)")
        }
    }

    // WindowServer can finish rearranging windows after the first AX writes.
    // Check only the original windows once, without delaying the viewport ack.
    private func verifyAfterDisplayChange(_ id: CGDirectDisplayID, size: CGSize, revision: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let bounds = Self.primaryBounds(for: id), bounds.size == size else { return }
            let usable = Self.usableBounds(for: id, display: bounds)
            self?.workQueue.async { [weak self] in
                guard let self, self.layoutRevision == revision else { return }
                for item in self.tracked {
                    guard Self.primaryBounds(for: id) == bounds else { return }
                    guard let frame = Self.readFrame(of: item.element),
                          frame.width >= 80, frame.height >= 60,
                          let dest = Self.fittedFrame(frame, usable: usable, source: item.source?.bounds,
                                                      original: item.originalFrame),
                          Self.isRelocatableWindow(item.element) else { continue }
                    guard Self.primaryBounds(for: id) == bounds else { return }
                    Self.applyFrame(dest, to: item.element, currentSize: frame.size, usable: usable)
                }
            }
        }
    }

    private func restoreWindowsSync() {
        layoutRevision += 1
        let items = tracked
        tracked.removeAll()
        guard !items.isEmpty, AXIsProcessTrusted() else { return }

        let selfPID = ProcessInfo.processInfo.processIdentifier
        for item in items {
            guard item.pid != selfPID else { continue }
            guard let current = Self.readFrame(of: item.element) else { continue }
            var destination = item.originalFrame
            if let source = item.source {
                guard CGDisplayIsActive(source.id) != 0 else { continue }
                destination = Self.restoredFrame(item.originalFrame, from: source.bounds, to: CGDisplayBounds(source.id))
            }
            Self.applyFrame(destination, to: item.element, currentSize: current.size)
        }
    }

    // Another monitor can become primary on wake. Keep a window's position on
    // its own physical display even when that display's global origin changes.
    static func restoredFrame(_ frame: CGRect, from originalDisplay: CGRect, to currentDisplay: CGRect) -> CGRect {
        frame.offsetBy(dx: currentDisplay.minX - originalDisplay.minX, dy: currentDisplay.minY - originalDisplay.minY)
    }

    private func recordOriginalFrameIfNeeded(element: AXUIElement, pid: pid_t, frame: CGRect, source: DisplayLocation?) {
        guard !tracked.contains(where: { $0.pid == pid && CFEqual($0.element, element) }) else { return }
        tracked.append(TrackedWindow(element: element, pid: pid, originalFrame: frame, source: source))
    }

    private static func activeDisplayBounds() -> [DisplayLocation] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        guard count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        return ids.prefix(Int(count)).map { DisplayLocation(id: $0, bounds: CGDisplayBounds($0)) }
            .filter { $0.bounds.width > 0 && $0.bounds.height > 0 }
    }

    private static func isRelocatableWindow(_ window: AXUIElement) -> Bool {
        var roleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXRoleAttribute as CFString, &roleRef) == .success,
              (roleRef as? String) == (kAXWindowRole as String) else {
            return false
        }

        var posSettable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(window, kAXPositionAttribute as CFString, &posSettable) == .success,
              posSettable.boolValue else {
            return false
        }

        var minRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minRef) == .success,
           (minRef as? Bool) == true {
            return false
        }

        var fsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(window, "AXFullScreen" as CFString, &fsRef) == .success,
           (fsRef as? Bool) == true {
            return false
        }

        return true
    }

    private static func readFrame(of window: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef else {
            return nil
        }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posRef as! AXValue, .cgPoint, &origin),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: origin, size: size)
    }

    private static func applyFrame(_ target: CGRect, to window: AXUIElement, currentSize: CGSize, usable: CGRect? = nil) {
        var origin = target.origin
        var size = target.size
        let shrinking = target.width < currentSize.width || target.height < currentSize.height

        var sizeSettable: DarwinBoolean = false
        let canResize = AXUIElementIsAttributeSettable(window, kAXSizeAttribute as CFString, &sizeSettable) == .success
            && sizeSettable.boolValue

        // When shrinking for a smaller virtual display, resize first so macOS doesn't clamp the
        // target position against the old window size; then re-apply size after moving in case
        // crossing displays adjusts backing metrics.
        if shrinking, canResize, let szVal = AXValueCreate(.cgSize, &size) {
            _ = AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, szVal)
        }
        if let ptVal = AXValueCreate(.cgPoint, &origin) {
            _ = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, ptVal)
        }
        if canResize, let szVal = AXValueCreate(.cgSize, &size) {
            _ = AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, szVal)
        }
        if let usable, let actual = readFrame(of: window) {
            // AXSize may change AXPosition or be constrained by the app. Check
            // what actually landed, including when shrinking or unable to resize.
            origin = fittedOrigin(target.origin, size: actual.size, usable: usable)
            guard actual.origin != origin else { return }
        }
        if usable != nil || !shrinking, let ptVal = AXValueCreate(.cgPoint, &origin) {
            _ = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, ptVal)
        }
    }
}
#endif
