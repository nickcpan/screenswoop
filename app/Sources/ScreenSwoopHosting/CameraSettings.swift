// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import Foundation

/// The extension approval panel moved from Privacy & Security in Sonoma to
/// Login Items & Extensions in Sequoia. These links never change a setting.
struct CameraSettings {
    private var lastResult: Bool?

    /// Per activation or setup window, never per poll or app focus change.
    mutating func open(automatically: Bool, modern: Bool, using openURL: (URL) -> Bool) -> Bool {
        if automatically, let lastResult { return lastResult }
        let destinations = modern ? [
            "com.apple.ExtensionsPreferences?extensionPointIdentifier=com.apple.system_extension.cmio.extension-point",
            "com.apple.LoginItems-Settings.extension?ExtensionItems",
            "com.apple.LoginItems-Settings.extension"
        ] : [
            "com.apple.settings.PrivacySecurity.extension",
            "com.apple.preference.security"
        ]
        for destination in destinations {
            if let url = URL(string: "x-apple.systempreferences:\(destination)"), openURL(url) {
                lastResult = true
                return true
            }
        }
        lastResult = false
        return false
    }
}
