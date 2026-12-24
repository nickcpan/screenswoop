import XCTest
@testable import SwiftDesk

@MainActor
final class RemoteAudioTests: XCTestCase {
    func testDefaultRemoteAudioPreferenceDefaultsToEnabled() {
        XCTAssertEqual(RemoteAudioPreference.storageKey, "defaultRemoteAudioEnabled")
        XCTAssertTrue(RemoteAudioPreference.defaultValue)
    }

    func testSessionAudioToggleAndResetOnClose() {
        let core = CoreClient()
        core.isPreview = true
        core.usePreviewStatus()
        let client = RemoteSession(core: core)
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
        let core = CoreClient()
        core.isPreview = true
        core.usePreviewStatus()
        let client = RemoteSession(core: core)
        client.simulatePreviewSessionConnected(session: UUID())

        XCTAssertFalse(client.remoteMicrophoneAllowed)
        XCTAssertEqual(client.microphoneSharing, .off)

        client.setSessionMicrophoneEnabled(true)
        XCTAssertEqual(client.microphoneSharing, .off)
        XCTAssertTrue(client.sessionAudioEnabled)

        client.closeSession()
        XCTAssertEqual(client.microphoneSharing, .off)
        XCTAssertNil(client.microphoneError)
    }

    func testCameraSharingRequiresHostSupport() {
        let core = CoreClient()
        core.isPreview = true
        core.usePreviewStatus()
        let client = RemoteSession(core: core)
        client.simulatePreviewSessionConnected(session: UUID())

        XCTAssertFalse(client.remoteCameraAllowed)
        XCTAssertEqual(client.cameraSharing, .off)

        client.setSessionCameraEnabled(true)
        XCTAssertEqual(client.cameraSharing, .off)
        XCTAssertNil(client.cameraError)
        XCTAssertTrue(client.sessionAudioEnabled)
        XCTAssertEqual(client.microphoneSharing, .off)

        client.closeSession()
        XCTAssertEqual(client.cameraSharing, .off)
    }

    func testMediaSharingStringsResolveAcrossAllLanguages() {
        for language in AppLanguage.supported {
            let l10n = Localization(language)
            let devices = ["camera", "microphone"]
            let states: [SessionMediaSharingState] = [.off, .authorizing, .waiting, .capturing]
            let statusKeys = devices.flatMap { device in states.map { $0.statusKey(for: device) } }
            let actionKeys = [
                "camera.share", "camera.stop", "camera.cancel", "camera.error.permission", "camera.off",
                "microphone.stop", "microphone.cancel", "microphone.off", "microphone.disabled",
                "camera.device", "microphone.device", "camera.error.selection", "microphone.error.selection"
            ]
            for key in statusKeys + actionKeys {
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
            "Open Installer…",
            "Unlock the remote Mac before sharing your microphone.",
            "microphone.disabled",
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
