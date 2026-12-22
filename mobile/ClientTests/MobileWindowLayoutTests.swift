import SwiftUI
import SwiftDeskCore
import SwiftDeskClient
import XCTest
@testable import ScreenSwoop

@MainActor
final class MobileWindowLayoutTests: XCTestCase {
    func testMediaButtonsFollowLiveHostAvailabilityAndFitWithOtherControls() throws {
        let session = MobileSession()
        let controller = RemoteDesktopController(session: session, prefs: MobilePreferences())
        let view = try XCTUnwrap(controller.view)
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 560)

        func button(_ id: String) throws -> UIButton {
            try XCTUnwrap(descendants(of: view, type: UIButton.self).first { $0.accessibilityIdentifier == id })
        }

        let mic = try button("session.microphone.toggle")
        let camera = try button("session.camera.toggle")
        XCTAssertTrue(mic.isHidden)
        XCTAssertTrue(camera.isHidden)

        let main = DisplayDescriptor(id: 2, name: "Main", width: 1920, height: 1080, scaleFactor: 1,
                                     isVirtual: false, isPrimary: true, isActive: true)
        session.simulateDisplayListForTesting([main], inputAllowed: true,
                                              mediaAvailability: .init(microphone: true, camera: true))
        view.layoutIfNeeded()
        for id in ["session.close", "session.audio", "session.keyboard", "session.collapse",
                   "session.microphone.toggle", "session.camera.toggle"] {
            let control = try button(id)
            XCTAssertFalse(control.isHidden, id)
            XCTAssertFalse(control.bounds.isEmpty, id)
            XCTAssertTrue(view.bounds.contains(control.convert(control.bounds, to: view)), id)
        }
        let audio = try button("session.audio")
        XCTAssertGreaterThan(mic.convert(mic.bounds, to: view).midY, audio.convert(audio.bounds, to: view).midY)
        XCTAssertEqual(mic.accessibilityLabel, String(localized: "Share Microphone"))
        XCTAssertEqual(mic.accessibilityValue, String(localized: "microphone.off"))
        XCTAssertEqual(camera.accessibilityLabel, String(localized: "camera.share"))
        XCTAssertEqual(camera.accessibilityValue, String(localized: "camera.off"))
        XCTAssertEqual(session.microphoneSharing, .off)
        XCTAssertEqual(session.cameraSharing, .off)

        session.simulateDisplayListForTesting([main], inputAllowed: true, mediaAvailability: .init(camera: true))
        XCTAssertTrue(mic.isHidden)
        XCTAssertFalse(camera.isHidden)
    }

    func testFlipButtonFitsAtNarrowWidthAndHidesWhenSharingStops() async throws {
        let session = MobileSession()
        let controller = RemoteDesktopController(session: session, prefs: MobilePreferences())
        let view = try XCTUnwrap(controller.view)
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 560)
        let devices = [CameraDevice(id: "front", name: "Front", position: .front),
                       CameraDevice(id: "back", name: "Back", position: .back)]
        session.simulateDisplayListForTesting([], inputAllowed: true,
                                              mediaAvailability: .init(microphone: true, camera: true))
        let flip = try XCTUnwrap(descendants(of: view, type: UIButton.self).first {
            $0.accessibilityIdentifier == "session.camera.flip.toolbar"
        })
        XCTAssertTrue(flip.isHidden)
        session.simulateCameraSharingForTesting(.waiting, devices: devices)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        view.layoutIfNeeded()
        XCTAssertFalse(flip.isHidden)
        XCTAssertTrue(flip.isEnabled)
        XCTAssertFalse(flip.bounds.isEmpty)
        XCTAssertTrue(view.bounds.contains(flip.convert(flip.bounds, to: view)))
        flip.sendActions(for: .touchUpInside)
        XCTAssertEqual(session.cameraPosition, .back)
        XCTAssertEqual(session.cameraSharing, .waiting)
        session.simulateCameraSharingForTesting(.off, devices: devices)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertTrue(flip.isHidden)
    }

    func testLockScreenOpensSecureKeyboardOncePerLockAndClosesOnUnlock() async throws {
        let session = MobileSession()
        let prefs = MobilePreferences()
        let controller = RemoteDesktopController(session: session, prefs: prefs)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previousWindow?.makeKey()
        }
        let textInput = try XCTUnwrap(descendants(of: controller.view, type: RemoteTextView.self).first)
        let canvas = try XCTUnwrap(descendants(of: controller.view, type: UIView.self).first {
            $0.accessibilityIdentifier == "session.desktop"
        })
        let size = CGSize(width: 32, height: 24)
        let image = try XCTUnwrap(UIGraphicsImageRenderer(size: size).image { context in
            context.fill(CGRect(origin: .zero, size: size))
        }.cgImage)

        func setDisplay(locked: Bool, inputAllowed: Bool = true) {
            session.simulateDisplayListForTesting([
                DisplayDescriptor(id: 2, name: "Main", width: 1920, height: 1080, scaleFactor: 1,
                                  isVirtual: false, isPrimary: true, isActive: true, showsLockScreen: locked),
            ], inputAllowed: inputAllowed)
        }

        setDisplay(locked: true, inputAllowed: false)
        session.simulateFrameForTesting(image)
        XCTAssertFalse(textInput.isFirstResponder)

        setDisplay(locked: true)
        XCTAssertFalse(textInput.isFirstResponder, "Wait for a frame on the lock screen's display")
        let keyboardShown = expectation(forNotification: UIResponder.keyboardDidShowNotification, object: nil)
        session.simulateFrameForTesting(image)
        XCTAssertTrue(textInput.isFirstResponder)
        XCTAssertTrue(textInput.isSecureTextEntry)
        await fulfillment(of: [keyboardShown], timeout: 3)
        controller.view.layoutIfNeeded()
        let keyboard = controller.view.convert(controller.view.keyboardLayoutGuide.layoutFrame, to: canvas)
        let desktopLayer = try XCTUnwrap(canvas.layer.sublayers?.first { $0.contents != nil })
        XCTAssertGreaterThan(keyboard.height, controller.view.safeAreaInsets.bottom)
        XCTAssertLessThanOrEqual(desktopLayer.frame.maxY, keyboard.minY + 1)

        let keyboardHidden = expectation(forNotification: UIResponder.keyboardDidHideNotification, object: nil)
        textInput.resignFirstResponder()
        await fulfillment(of: [keyboardHidden], timeout: 3)
        session.simulateFrameForTesting(image)
        XCTAssertFalse(textInput.isFirstResponder, "Respect manual dismissal until the next lock")

        setDisplay(locked: false)
        session.simulateFrameForTesting(image)
        XCTAssertTrue(textInput.becomeFirstResponder())
        textInput.text = "desktop draft"
        setDisplay(locked: true)
        XCTAssertTrue(textInput.isSecureTextEntry, "Protect an existing keyboard even before the first lock frame")
        XCTAssertEqual(textInput.text, "")
        session.simulateFrameForTesting(image)
        XCTAssertTrue(textInput.isFirstResponder)
        textInput.text = "temporary test text"

        setDisplay(locked: false)
        XCTAssertFalse(textInput.isFirstResponder)
        XCTAssertEqual(textInput.text, "")
    }

    func testDisplayMenuRemembersModeAcrossConnectionsAndDefaultsToFit() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let main = DisplayDescriptor(id: 2, name: "Main", width: 1920, height: 1080, scaleFactor: 1,
                                     isVirtual: false, isPrimary: true, isActive: true)

        func connect() -> (RemoteDesktopController, MobileSession) {
            let session = MobileSession()
            let controller = RemoteDesktopController(session: session, prefs: MobilePreferences(defaults: defaults))
            controller.view.frame = CGRect(x: 0, y: 0, width: 834, height: 600)
            session.simulateDisplayListForTesting([main], inputAllowed: true, adaptiveDisplay: true)
            controller.view.layoutIfNeeded()
            return (controller, session)
        }

        func choose(_ title: String, in controller: RemoteDesktopController) throws {
            let button = try XCTUnwrap(descendants(of: controller.view, type: UIButton.self).first {
                $0.accessibilityIdentifier == "session.displays"
            })
            let action = try XCTUnwrap(button.menu?.children.first { $0.title == title } as? UIAction)
            button.sendAction(action)
        }

        let (first, initialSession) = connect()
        XCTAssertTrue(initialSession.diagnosticReport().contains("requestFit reason=autoFit"))
        try choose(String(localized: "Main Physical Display"), in: first)
        XCTAssertFalse(MobilePreferences(defaults: defaults).autoFitOnConnect)

        let (second, physicalSession) = connect()
        XCTAssertFalse(physicalSession.diagnosticReport().contains("requestFit"))
        try choose(String(localized: "Fit to Window"), in: second)
        XCTAssertTrue(MobilePreferences(defaults: defaults).autoFitOnConnect)
        XCTAssertTrue(connect().1.diagnosticReport().contains("requestFit reason=autoFit"))
    }

    func testScaleAndHiDPIRefitWithoutAnotherLayoutPass() async throws {
        func checkRefit(_ expected: String, change: (MobilePreferences) -> Void) async throws {
            let suite = UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let prefs = MobilePreferences(defaults: defaults)
            let session = MobileSession()
            let controller = RemoteDesktopController(session: session, prefs: prefs)
            controller.view.frame = CGRect(x: 0, y: 0, width: 1440, height: 900)
            session.simulateDisplayListForTesting([
                DisplayDescriptor(id: 3, name: "Fit", width: 1440, height: 900, scaleFactor: 1,
                                  isVirtual: true, isPrimary: true, isActive: true),
            ], inputAllowed: true, adaptiveDisplay: true)
            controller.view.layoutIfNeeded()

            change(prefs)
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            withExtendedLifetime(controller) {
                let requests = session.diagnosticReport().split(separator: "\n").filter { $0.contains("requestFit ") }
                XCTAssertEqual(requests.count, 1)
                XCTAssertTrue(requests.first?.contains("reason=preset " + expected) == true)
            }
        }

        try await checkRefit("preset=low hidpi=Auto target=1024x640") { $0.adaptiveResolution = .largerText }
        try await checkRefit("preset=balanced hidpi=Off target=1440x900") { $0.hiDPIMode = .off }
    }

    func testInputModeIconTracksToolbarAndSettingsImmediately() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = MobilePreferences(defaults: defaults)
        let controller = RemoteDesktopController(session: MobileSession(), prefs: prefs)
        let button = try XCTUnwrap(descendants(of: controller.view, type: UIButton.self).first {
            $0.accessibilityIdentifier == "session.inputMode"
        })
        let touch = try XCTUnwrap(button.configuration?.image)
        XCTAssertEqual(button.accessibilityLabel, String(localized: "Touch Mode"))

        button.sendActions(for: .touchUpInside)
        XCTAssertEqual(prefs.inputMode, .trackpad)
        XCTAssertEqual(button.accessibilityLabel, String(localized: "Mouse Mode"))
        XCTAssertNotEqual(try XCTUnwrap(button.configuration?.image), touch)

        prefs.inputMode = .touch
        XCTAssertEqual(button.accessibilityLabel, String(localized: "Touch Mode"))
        XCTAssertEqual(button.configuration?.image, touch)
    }

    func testSessionToolbarKeepsAllActionsWhenResizing() throws {
        let session = MobileSession()
        session.simulateDisplayListForTesting([
            DisplayDescriptor(id: 2, name: "Main", width: 1920, height: 1080, scaleFactor: 1,
                              isVirtual: false, isPrimary: true, isActive: true),
        ], inputAllowed: true, adaptiveDisplay: true)
        let controller = RemoteDesktopController(session: session, prefs: MobilePreferences())
        let view = try XCTUnwrap(controller.view)
        let actions = ["close", "displays", "audio", "inputMode", "controls", "keyboard", "collapse"]
        let allButtons = descendants(of: view, type: UIButton.self)
        let buttons = try actions.map { name in
            try XCTUnwrap(allButtons.first {
                $0.accessibilityIdentifier == "session.\(name)"
            })
        }

        for width: CGFloat in [834, 420, 375, 320, 700] {
            view.frame = CGRect(x: 0, y: 0, width: width, height: 500)
            view.setNeedsLayout()
            view.layoutIfNeeded()
            var previousEdge: CGFloat = 0
            for button in buttons {
                XCTAssertFalse(button.isHidden)
                let frame = button.convert(button.bounds, to: view)
                XCTAssertGreaterThanOrEqual(frame.width, 36)
                XCTAssertGreaterThanOrEqual(frame.minX, previousEdge)
                XCTAssertTrue(view.bounds.contains(frame))
                previousEdge = frame.maxX
            }
        }
    }

    func testFormReflowsAcrossBreakpoint() async throws {
        let hosting = UIHostingController(rootView: MobileRootView())
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let parent = UIViewController()
        window.rootViewController = parent
        window.isHidden = false
        defer { window.isHidden = true }
        parent.addChild(hosting)
        parent.view.addSubview(hosting.view)
        hosting.didMove(toParent: parent)
        for width: CGFloat in [834, 700, 699, 375, 320, 700] {
            hosting.view.frame = CGRect(x: 0, y: 0, width: width, height: 486)
            hosting.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(180))
            let fields = descendants(of: hosting.view, type: UITextField.self)
            let address = try XCTUnwrap(fields.first { !$0.isSecureTextEntry })
            let password = try XCTUnwrap(fields.first { $0.isSecureTextEntry })
            let addressFrame = address.convert(address.bounds, to: hosting.view)
            let passwordFrame = password.convert(password.bounds, to: hosting.view)
            XCTAssertTrue(hosting.view.bounds.contains(addressFrame), "Address at width \(width)")
            XCTAssertTrue(hosting.view.bounds.contains(passwordFrame), "Password at width \(width)")
            if width >= 700 {
                XCTAssertLessThan(addressFrame.maxX, passwordFrame.minX)
            } else {
                XCTAssertLessThan(addressFrame.maxY, passwordFrame.minY)
            }
        }
    }

    private func descendants<T: UIView>(of view: UIView, type: T.Type) -> [T] {
        view.subviews.compactMap { $0 as? T } + view.subviews.flatMap { descendants(of: $0, type: type) }
    }
}
