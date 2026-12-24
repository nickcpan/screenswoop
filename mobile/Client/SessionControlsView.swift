import AVFoundation
import Combine
import SwiftUI
import UIKit

struct SessionControlsView: View {
    @ObservedObject var session: MobileSession
    @ObservedObject var prefs: MobilePreferences
    let onFit: () -> Void
    let onSelectDisplay: (RemoteDisplay?) -> Void
    let onDisconnect: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var copiedLog = false

    private var microphoneRouteChanges: AnyPublisher<Notification, Never> {
        let center = NotificationCenter.default
        let routeChanges = center.publisher(for: AVAudioSession.routeChangeNotification)
        if #available(iOS 26, *) {
            return routeChanges.merge(with: center.publisher(for: AVAudioSession.availableInputsChangeNotification))
                .eraseToAnyPublisher()
        }
        return routeChanges.eraseToAnyPublisher()
    }

    private var frameResolutionText: String? {
        guard let frame = session.latestFrame else { return nil }
        let base = "\(Int(frame.desktopSize.width)) × \(Int(frame.desktopSize.height))"
        if session.displayLayout.activeDisplay?.isRetina == true {
            return "\(base) · 2×"
        }
        return base
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    connectionHeaderCard
                    inputModeSection
                    displaySection
                    streamSection
                    actionsSection
                }
                .padding(18)
            }
            .background(MobileTheme.background.ignoresSafeArea())
            .navigationTitle("Session Controls")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
        .tint(MobileTheme.accent)
    }

    private var connectionHeaderCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: session.secured ? "lock.shield.fill" : "display")
                    .font(.title3)
                    .foregroundStyle(session.secured ? .green : MobileTheme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.name.isEmpty ? String(localized: "Remote Mac") : session.name)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text(session.transport)
                        if session.secured {
                            Text(verbatim: "· E2EE")
                                .foregroundStyle(.green)
                        }
                        if !session.inputAllowed {
                            Text("· View Only")
                                .foregroundStyle(.orange)
                        }
                        if session.remoteHostEdition == .basic {
                            Text("· Basic Host")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                }
                Spacer()
            }

            HStack(spacing: 8) {
                if let res = frameResolutionText {
                    telemetryChip(icon: "aspectratio", text: res)
                }
                telemetryChip(icon: "speedometer", text: MobilePreferences.frameRateLabel(session.liveFPS))
                if let rtt = session.rttMs {
                    telemetryChip(icon: "waveform.path.ecg", text: String(localized: "\(rtt) ms"))
                }
            }
        }
        .padding(14)
        .deskCard()
    }

    private func telemetryChip(icon: String, text: String) -> some View {
        Label(text, systemImage: icon)
            .font(.caption.weight(.medium).monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(MobileTheme.fieldFill, in: Capsule())
    }

    private var inputModeSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Input Mode")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    ForEach(MobileInputMode.allCases) { mode in
                        let selected = prefs.inputMode == mode
                        Button {
                            withAnimation(.snappy(duration: 0.18)) { prefs.inputMode = mode }
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: mode.icon)
                                    .font(.subheadline.weight(.semibold))
                                Text(mode.title)
                                    .font(.subheadline.weight(.semibold))
                            }
                            .foregroundStyle(selected ? .white : .primary)
                            .frame(maxWidth: .infinity)
                            .frame(height: 38)
                            .background(selected ? MobileTheme.action : MobileTheme.fieldFill,
                                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }

                if prefs.inputMode == .trackpad {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Cursor Speed")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(prefs.cursorSpeedLabel)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $prefs.cursorSpeed, in: 0.5...2.5, step: 0.05)
                    }

                    Text("Slide to move · Tap to click · 2-finger tap for right-click · Press & slide to drag · 2-finger slide to scroll")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Tap directly on the screen to click, press & hold for right-click, or drag with one finger.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(14)
            .deskCard()
        }
    }

    private var displaySection: some View {
        let layout = session.displayLayout
        let screens = layout.physicalDisplays
        let busy = session.displayChange == .waiting
        return VStack(alignment: .leading, spacing: 12) {
            Text("Remote Display")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            VStack(spacing: 10) {
                if session.supportsAdaptiveDisplay {
                    let canFit = session.fitAvailable && session.inputAllowed && !layout.locked && !busy
                    Button {
                        onFit()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(layout.isFitted ? MobileTheme.accent : .primary)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Fit to Window")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Text(session.fitAvailable ? "Match the Mac display to this screen" : "Update ScreenSwoop on the Mac")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if layout.isFitted {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(MobileTheme.accent)
                            }
                        }
                        .padding(12)
                        .background(layout.isFitted ? MobileTheme.selection : MobileTheme.fieldFill,
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(layout.isFitted ? MobileTheme.accent.opacity(0.6) : MobileTheme.cardBorder)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(!canFit)
                    .opacity(canFit ? 1 : 0.45)

                    if layout.isFitted {
                        VStack(alignment: .leading, spacing: 10) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Display Scale")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                MobileAdaptiveResolutionPicker(selection: $prefs.adaptiveResolution)
                                    .disabled(!session.inputAllowed || layout.locked || busy)
                            }

                            if session.supportsHiDPI {
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        Text("Retina HiDPI")
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(.secondary)
                                        Spacer()
                                        if layout.activeDisplay?.isRetina == true {
                                            Text("2× Active")
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(MobileTheme.accent)
                                        }
                                    }
                                    HStack(spacing: 6) {
                                        ForEach(MobileHiDPIMode.allCases) { mode in
                                            let selected = prefs.hiDPIMode == mode
                                            Button {
                                                withAnimation(.snappy(duration: 0.18)) { prefs.hiDPIMode = mode }
                                            } label: {
                                                Text(mode.title)
                                                    .font(.caption.weight(.semibold))
                                                    .foregroundStyle(selected ? .white : .secondary)
                                                    .frame(maxWidth: .infinity)
                                                    .frame(height: 32)
                                                    .background(selected ? MobileTheme.action : MobileTheme.fieldFill,
                                                                in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                    .disabled(!session.inputAllowed || layout.locked || busy)
                                }
                            }
                        }
                        .padding(.horizontal, 2)
                        .padding(.top, 2)
                    }
                } else {
                    Label("Adaptive virtual displays are not supported by this host.", systemImage: "display")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                if layout.isFitted && screens.isEmpty {
                    physicalButton(
                        title: String(localized: "Main Physical Display"),
                        subtitle: String(localized: "Return to Mac’s physical screen"),
                        selected: false, disabled: layout.locked || busy
                    ) {
                        onSelectDisplay(nil)
                    }
                }
                ForEach(screens) { display in
                    physicalButton(
                        title: display.title,
                        subtitle: "\(display.width) × \(display.height)",
                        selected: display.id == layout.current && !layout.isFitted,
                        disabled: layout.locked || busy
                    ) {
                        onSelectDisplay(display)
                    }
                }

                if layout.deferred {
                    Label("Fit applies automatically after the Mac is unlocked.", systemImage: "lock")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if layout.locked {
                    Label("Unlock the Mac to switch displays.", systemImage: "lock")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(14)
            .deskCard()
        }
    }

    private func physicalButton(title: String, subtitle: String, selected: Bool, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: "display")
                    .foregroundStyle(selected ? MobileTheme.accent : .secondary)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(MobileTheme.accent)
                }
            }
            .padding(11)
            .background(selected ? MobileTheme.selection : MobileTheme.fieldFill,
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
    }

    private var streamSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Stream Quality & Frame Rate")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Target Frame Rate")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                        Spacer()
                        Text(prefs.targetFPS == 0 ? prefs.autoFPSLabel : MobilePreferences.frameRateLabel(Int(prefs.targetFPS)))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 6) {
                        ForEach([0] + MobilePreferences.frameRates, id: \.self) { value in
                            let selected = prefs.targetFPS == value
                            Button {
                                withAnimation(.snappy(duration: 0.18)) { prefs.targetFPS = value }
                            } label: {
                                Text(value == 0 ? String(localized: "Auto") : String(value))
                                    .font(.caption.weight(.semibold).monospacedDigit())
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                                    .foregroundStyle(selected ? .white : .secondary)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 34)
                                    .background(selected ? MobileTheme.action : MobileTheme.fieldFill,
                                                in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    Text("Image Quality")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                    HStack(spacing: 6) {
                        ForEach(MobileImageQuality.allCases) { option in
                            let selected = prefs.imageQuality == option
                            Button {
                                withAnimation(.snappy(duration: 0.18)) { prefs.imageQuality = option }
                            } label: {
                                VStack(spacing: 2) {
                                    Text(option.title)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(selected ? .white : .primary)
                                    Text(option.subtitle)
                                        .font(.system(size: 10))
                                        .foregroundStyle(selected ? .white.opacity(0.85) : .secondary)
                                }
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .padding(.vertical, 9)
                                .padding(.horizontal, 4)
                                .background(selected ? MobileTheme.action : MobileTheme.fieldFill,
                                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Toggle(isOn: Binding(
                        get: { session.audioAllowed && session.audioEnabled },
                        set: { session.setAudioEnabled($0) }
                    )) {
                        Label("Remote Audio", systemImage: session.audioAllowed && session.audioEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                    }
                    .disabled(!session.audioAllowed)

                    if !session.audioAllowed {
                        Text("Audio is disabled on the remote Mac.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Changes audio for this session only.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Toggle(isOn: Binding(
                        get: { session.microphoneSharing.isEnabled },
                        set: { session.setMicrophoneEnabled($0) }
                    )) {
                        Label("Share Microphone", systemImage: session.microphoneSharing.isCapturing ? "mic.fill" : "mic")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                    }
                    .disabled(!session.microphoneAllowed || session.phase != .viewing)
                    .accessibilityHint(Text(LocalizedStringKey(session.microphoneSharing.statusKey(for: "microphone"))))
                    .accessibilityIdentifier("session.microphone.share")

                    if session.microphoneSharing.isCapturing, !session.microphoneDevices.isEmpty {
                        Picker("microphone.device", selection: Binding(
                            get: { session.microphoneID },
                            set: { session.selectMicrophone(id: $0) }
                        )) {
                            Text("microphone.defaultInput").tag(nil as String?)
                            ForEach(session.microphoneDevices) { device in
                                Text(verbatim: device.name).tag(Optional(device.id))
                            }
                            if let id = session.microphoneID, !session.microphoneDevices.contains(where: { $0.id == id }) {
                                Text("microphone.unavailableInput").tag(Optional(id))
                            }
                        }
                        .disabled(session.isSelectingMicrophone)
                        .accessibilityIdentifier("session.microphone.device")
                    }

                    Group {
                        if let error = session.microphoneError {
                            Text(error).foregroundStyle(.orange)
                        } else if !session.microphoneAllowed {
                            Text("microphone.disabled")
                        } else {
                            Text(LocalizedStringKey(session.microphoneSharing.statusKey(for: "microphone")))
                                .foregroundStyle(session.microphoneSharing.isCapturing ? Color.red : Color.secondary)
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
                .onAppear { session.refreshMicrophoneDevices() }
                .onReceive(microphoneRouteChanges.receive(on: DispatchQueue.main)) { _ in
                    session.refreshMicrophoneDevices()
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Toggle(isOn: Binding(
                        get: { session.cameraSharing.isEnabled },
                        set: { session.setCameraEnabled($0) }
                    )) {
                        Label("camera.share", systemImage: session.cameraSharing.isCapturing ? "video.fill" : "video")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                    }
                    .disabled(!session.cameraAllowed || session.phase != .viewing)
                    .accessibilityHint(Text(LocalizedStringKey(session.cameraSharing.statusKey(for: "camera"))))
                    .accessibilityIdentifier("session.camera.share")

                    if session.canFlipCamera || session.isFlippingCamera {
                        Button {
                            session.flipCamera()
                        } label: {
                            HStack {
                                Label("camera.flip", systemImage: "camera.rotate")
                                Spacer()
                                Text(LocalizedStringKey(session.cameraPosition == .back ? "camera.back" : "camera.front"))
                                    .foregroundStyle(.secondary)
                            }
                            .font(.subheadline)
                        }
                        .disabled(!session.canFlipCamera)
                        .accessibilityIdentifier("session.camera.flip")
                    }

                    Group {
                        if let error = session.cameraError {
                            Text(error).foregroundStyle(.orange)
                        } else if !session.cameraAllowed {
                            Text("camera.disabled")
                        } else {
                            Text(LocalizedStringKey(session.cameraSharing.statusKey(for: "camera")))
                                .foregroundStyle(session.cameraSharing.isCapturing ? Color.red : Color.secondary)
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(14)
            .deskCard()
        }
    }

    private var actionsSection: some View {
        VStack(spacing: 10) {
            Button {
                UIPasteboard.general.string = session.diagnosticReport()
                copiedLog = true
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1.5))
                    copiedLog = false
                }
            } label: {
                HStack {
                    Label(copiedLog ? "Debug Log Copied" : "Copy Display & Session Debug Log",
                          systemImage: copiedLog ? "checkmark.circle.fill" : "doc.on.doc")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(copiedLog ? .green : .primary)
                    Spacer()
                }
                .padding(13)
                .background(MobileTheme.cardFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)

            Button(role: .destructive) {
                dismiss()
                onDisconnect()
            } label: {
                Label("Disconnect", systemImage: "rectangle.portrait.and.arrow.right")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity)
                    .padding(13)
                    .background(Color.red.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
        }
    }
}
