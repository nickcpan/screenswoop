// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

#if compiler(>=6.2)
import AppKit
import SwiftDesk
import Testing

// Exercise AppKit's real .terminateLater loop in a child process. Only the
// updater's post-shutdown callback can produce the expected exit code.
@Test func updateTerminationAllowsMainActorShutdown() async {
    await #expect(processExitsWith: .exitCode(42)) {
        let delegate = await MainActor.run { ScreenSwoopAppDelegate() }
        Task { @MainActor in
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            app.delegate = delegate
            ScreenSwoopAppDelegate.terminate {
                await Task.yield()
                _exit(42)
            }
        }
        // The timeout must be able to fire even when the main queue is blocked.
        try await Task.sleep(for: .seconds(5))
        withExtendedLifetime(delegate) { _exit(1) }
    }
}
#endif
