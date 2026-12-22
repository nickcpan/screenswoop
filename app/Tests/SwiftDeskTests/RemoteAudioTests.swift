import XCTest
@testable import SwiftDesk

@MainActor
final class RemoteAudioTests: XCTestCase {
    func testDefaultRemoteAudioPreferenceDefaultsToEnabled() {
        XCTAssertEqual(RemoteAudioPreference.storageKey, "defaultRemoteAudioEnabled")
        XCTAssertTrue(RemoteAudioPreference.defaultValue)
    }

    func testSessionAudioToggleAndResetOnClose() {
        let client = CoreClient()
        client.isPreview = true
        client.usePreviewStatus()
        client.simulatePreviewSessionConnected(session: UUID())

        XCTAssertTrue(client.remoteAudioAllowed)
        XCTAssertTrue(client.sessionAudioEnabled)

        client.setSessionAudioEnabled(false)
        XCTAssertFalse(client.sessionAudioEnabled)

        client.setSessionAudioEnabled(true)
        XCTAssertTrue(client.sessionAudioEnabled)

        client.setSessionAudioEnabled(false)
        client.closeSession()
        XCTAssertTrue(client.remoteAudioAllowed)
        XCTAssertEqual(client.sessionAudioEnabled, RemoteAudioPreference.defaultValue)
    }

    func testMicrophoneRequiresHostSupportAndDoesNotChangeRemoteAudio() {
        let client = CoreClient()
        client.isPreview = true
        client.usePreviewStatus()
        client.simulatePreviewSessionConnected(session: UUID())

        XCTAssertFalse(client.remoteMicrophoneAllowed)
        XCTAssertFalse(client.microphoneStarting)
        XCTAssertFalse(client.microphoneActive)

        client.setSessionMicrophoneEnabled(true)
        XCTAssertFalse(client.microphoneStarting)
        XCTAssertFalse(client.microphoneActive)
        XCTAssertTrue(client.sessionAudioEnabled)

        client.closeSession()
        XCTAssertFalse(client.microphoneActive)
        XCTAssertNil(client.microphoneError)
    }

    func testCameraSharingRequiresHostSupport() {
        let client = CoreClient()
        client.isPreview = true
        client.usePreviewStatus()
        client.simulatePreviewSessionConnected(session: UUID())

        XCTAssertFalse(client.remoteCameraAllowed)
        XCTAssertFalse(client.cameraStarting)
        XCTAssertFalse(client.cameraActive)

        client.setSessionCameraEnabled(true)
        XCTAssertFalse(client.cameraStarting)
        XCTAssertFalse(client.cameraActive)
        XCTAssertNil(client.cameraError)
        XCTAssertTrue(client.sessionAudioEnabled)
        XCTAssertFalse(client.microphoneActive)

        client.closeSession()
        XCTAssertFalse(client.cameraActive)
    }

    func testCameraStringsResolveAcrossAllLanguages() {
        for language in AppLanguage.supported {
            let l10n = Localization(language)
            for key in ["camera.share", "camera.live", "camera.stop", "camera.error.permission"] {
                XCTAssertNotEqual(l10n(key), key, "\(language.rawValue) missing \(key)")
            }
        }
    }

    func testAudioStringsAreLocalizedAcrossAllLanguages() {
        let keys = [
            "Audio",
            "Enable remote audio by default",
            "Mute Audio",
            "Unmute Audio",
            "Audio Disabled",
            "Audio is disabled by the remote Mac.",
            "Share Microphone",
            "Client microphone",
            "Install ScreenSwoop Microphone…",
            "Unlock the remote Mac before sharing your microphone.",
            "Mute Microphone",
            "Install ScreenSwoop Microphone and allow Client microphone on the remote Mac, then reconnect.",
        ]
        for language in AppLanguage.supported {
            let l10n = Localization(language)
            for key in keys {
                let value = l10n(key)
                XCTAssertFalse(value.isEmpty, "\(language.rawValue) missing \(key)")
                if language == .simplifiedChinese {
                    XCTAssertNotEqual(value, key, "zh-Hans should translate \(key)")
                }
            }
        }
    }
}
