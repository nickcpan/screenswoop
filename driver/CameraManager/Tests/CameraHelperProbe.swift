// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import Foundation

/// Read-only smoke test. Run with a signed helper and the matching Direct identity.
@main
struct CameraHelperProbe {
    static func main() async {
        guard CommandLine.arguments.count == 2 else { exit(2) }
        let client = CameraHelperClient(bundle: URL(fileURLWithPath: CommandLine.arguments[1]))
        for await event in client.events(for: .status) {
            print(event)
            switch event {
            case .failed, .approvalPending: exit(1)
            default: return
            }
        }
        exit(1)
    }
}
