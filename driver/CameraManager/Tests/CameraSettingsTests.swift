// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import Foundation

@main
struct CameraSettingsTests {
    private static let cameraExtensions = "x-apple.systempreferences:com.apple.ExtensionsPreferences?extensionPointIdentifier=com.apple.system_extension.cmio.extension-point"
    private static let extensionItems = "x-apple.systempreferences:com.apple.LoginItems-Settings.extension?ExtensionItems"
    private static let loginItems = "x-apple.systempreferences:com.apple.LoginItems-Settings.extension"
    private static let privacySecurity = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension"
    private static let legacySecurity = "x-apple.systempreferences:com.apple.preference.security"

    static func main() {
        testModernCameraExtensions()
        testModernFallback()
        testLegacyFallback()
        testRepeatedAutomaticAndManualRequests()
        print("ScreenSwoop Camera settings checks passed")
    }

    private static func testModernCameraExtensions() {
        var settings = CameraSettings()
        var opener = RecordingOpener(successfulURL: cameraExtensions)
        let opened = settings.open(automatically: true, modern: true) { opener.open($0) }
        expect(opened && opener.attempts == [cameraExtensions], "Expected to open Camera Extensions directly")
    }

    private static func testModernFallback() {
        let destinations = [cameraExtensions, extensionItems, loginItems]
        for (index, destination) in destinations.enumerated().dropFirst() {
            var settings = CameraSettings()
            var opener = RecordingOpener(successfulURL: destination)
            let opened = settings.open(automatically: true, modern: true) { opener.open($0) }
            expect(opened && opener.attempts == Array(destinations.prefix(index + 1)), "Unexpected modern fallback order")
        }
    }

    private static func testLegacyFallback() {
        var settings = CameraSettings()
        var opener = RecordingOpener(successfulURL: privacySecurity)
        let opened = settings.open(automatically: false, modern: false) { opener.open($0) }
        expect(opened && opener.attempts == [privacySecurity], "Expected to open Privacy & Security directly")

        opener = RecordingOpener(successfulURL: legacySecurity)
        let openedFallback = settings.open(automatically: false, modern: false) { opener.open($0) }
        expect(openedFallback && opener.attempts == [privacySecurity, legacySecurity], "Unexpected legacy fallback order")
    }

    private static func testRepeatedAutomaticAndManualRequests() {
        for successfulURL in [cameraExtensions, nil] {
            var settings = CameraSettings()
            var opener = RecordingOpener(successfulURL: successfulURL)
            let opened = settings.open(automatically: true, modern: true) { opener.open($0) }
            let expectedAttempts = successfulURL == nil ? [cameraExtensions, extensionItems, loginItems] : [cameraExtensions]
            expect(opened == (successfulURL != nil) && opener.attempts == expectedAttempts, "Unexpected initial settings result")

            _ = settings.open(automatically: true, modern: true) { opener.open($0) }
            expect(opener.attempts == expectedAttempts, "Repeated automatic requests must skip the opener")

            opener = RecordingOpener(successfulURL: cameraExtensions)
            for _ in 0..<2 {
                let reopened = settings.open(automatically: false, modern: true) { opener.open($0) }
                expect(reopened, "Manual requests must be able to reopen settings")
            }
            expect(opener.attempts == [cameraExtensions, cameraExtensions], "Each manual request must reach the opener")
        }
    }

    private static func expect(_ condition: Bool, _ message: String, line: UInt = #line) {
        guard condition else {
            FileHandle.standardError.write(Data("CameraSettingsTests.swift:\(line): \(message)\n".utf8))
            exit(1)
        }
    }

    private struct RecordingOpener {
        let successfulURL: String?
        var attempts: [String] = []

        mutating func open(_ url: URL) -> Bool {
            attempts.append(url.absoluteString)
            return url.absoluteString == successfulURL
        }
    }
}
