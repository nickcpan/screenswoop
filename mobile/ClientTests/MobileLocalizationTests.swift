// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import XCTest
@testable import ScreenSwoop

final class MobileLocalizationTests: XCTestCase {
    private let languages = ["en", "zh-Hans", "zh-Hant", "ja", "de", "fr"]

    // Read each packaged table directly so a missing translation can't fall back to English.
    private func strings(_ table: String, language: String) throws -> [String: String] {
        let url = try XCTUnwrap(Bundle.main.resourceURL)
            .appendingPathComponent("\(language).lproj/\(table).strings")
        return try PropertyListDecoder().decode([String: String].self, from: Data(contentsOf: url))
    }

    func testPackagedTranslationsAndFormatArguments() throws {
        let argument = try Regex(#"%(?:\d+\$)?(?:@|lld|ld|d|f|u)"#)
        func arguments(in string: String) -> [Substring] {
            string.matches(of: argument).map { string[$0.range] }
        }
        for table in ["InfoPlist", "Localizable"] {
            let reference = try strings(table, language: "en")
            XCTAssertFalse(reference.isEmpty)
            for language in languages {
                let translations = try strings(table, language: language)
                XCTAssertEqual(Set(translations.keys), Set(reference.keys), "\(language) \(table)")
                for (key, value) in translations {
                    XCTAssertFalse(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "\(language) \(key)")
                    let source = try XCTUnwrap(reference[key])
                    XCTAssertEqual(arguments(in: value), arguments(in: source), "\(language) \(key)")
                }
            }
        }
    }

    @MainActor
    func testLocalizedPreferencesAndSessionMessages() throws {
        let language = try XCTUnwrap(Bundle.main.preferredLocalizations.first)
        let table = try strings("Localizable", language: language)
        XCTAssertEqual(String(localized: "Share Microphone"), table["Share Microphone"])
        XCTAssertNotNil(try strings("InfoPlist", language: language)["NSMicrophoneUsageDescription"])
        XCTAssertEqual(String(localized: "camera.share"), table["camera.share"])
        let states: [SessionMediaSharingState] = [.off, .authorizing, .waiting, .capturing]
        for device in ["camera", "microphone"] {
            for state in states {
                let key = state.statusKey(for: device)
                XCTAssertEqual(String(localized: String.LocalizationValue(key)), try XCTUnwrap(table[key]))
                let toolbarKey = state.controlStatusKey(for: device)
                XCTAssertEqual(String(localized: String.LocalizationValue(toolbarKey)), try XCTUnwrap(table[toolbarKey]))
            }
        }
        XCTAssertEqual(String(localized: "camera.stop"), table["camera.stop"])
        XCTAssertNotNil(try strings("InfoPlist", language: language)["NSCameraUsageDescription"])
        XCTAssertEqual(MobileInputMode.trackpad.title, table["Mouse"])
        XCTAssertEqual(MobileAdaptiveResolution.moreSpace.shortLabel, table["Native"])
        XCTAssertEqual(MobileImageQuality.balanced.subtitle, table["Smooth & crisp"])
        XCTAssertEqual(MobilePreferences.frameRateLabel(60),
                       try XCTUnwrap(table["%lld fps"]).replacingOccurrences(of: "%lld", with: "60"))
        XCTAssertEqual(MobileSessionError("Incorrect connection password.").message,
                       table["The password was rejected. Enter the current password from the host."])
    }
}
