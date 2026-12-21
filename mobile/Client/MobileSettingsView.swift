import SwiftUI

struct MobileSettingsView: View {
    @ObservedObject var prefs: MobilePreferences
    @Environment(\.dismiss) private var dismiss
    @State private var showKey = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Discover Macs on Local Network", isOn: $prefs.lanDiscoveryEnabled)
                    Picker("Network", selection: $prefs.server.useCustomServer) {
                        Text("Direct connection").tag(false)
                        Text("Self-Hosted").tag(true)
                    }
                    .pickerStyle(.segmented)

                    if prefs.server.useCustomServer {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("ScreenSwoop Relay Server")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            TextField(text: $prefs.server.relayServer) {
                                Text(verbatim: "relay.example.com")
                            }
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .font(.body.monospaced())
                        }
                        .padding(.vertical, 2)

                        VStack(alignment: .leading, spacing: 6) {
                            Text("Access Token (optional)")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            HStack {
                                Group {
                                    if showKey {
                                        TextField("Relay access token", text: $prefs.server.publicKey)
                                    } else {
                                        SecureField("Relay access token", text: $prefs.server.publicKey)
                                    }
                                }
                                .keyboardType(.asciiCapable)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.body.monospaced())
                                Button {
                                    showKey.toggle()
                                } label: {
                                    Image(systemName: showKey ? "eye.slash" : "eye")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(showKey ? "Hide access token" : "Show access token")
                            }
                        }
                        .padding(.vertical, 2)
                    }
                } header: {
                    Text("Network")
                } footer: {
                    if prefs.server.useCustomServer {
                        Text("Enter a domain like relay.example.com (uses wss:// on port 443) or ws://host:port for local testing. All video, audio, and input remain end-to-end encrypted.")
                    } else {
                        Text("Connect directly over LAN or VPN. Choose Self-Hosted to use your own relay.")
                    }
                }

                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Fit to Window Scale")
                            .font(.subheadline.weight(.medium))
                        MobileAdaptiveResolutionPicker(selection: $prefs.adaptiveResolution)
                    }
                    .padding(.vertical, 4)

                    Picker("Retina HiDPI", selection: $prefs.hiDPIMode) {
                        ForEach(MobileHiDPIMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    Picker("Frame Rate", selection: $prefs.targetFPS) {
                        Text(prefs.autoFPSLabel).tag(Int32(0))
                        ForEach(MobilePreferences.frameRates, id: \.self) { fps in
                            Text(MobilePreferences.frameRateLabel(Int(fps))).tag(fps)
                        }
                    }

                    Picker("Image Quality", selection: $prefs.imageQuality) {
                        ForEach(MobileImageQuality.allCases) { quality in
                            Text("\(quality.title) — \(quality.subtitle)").tag(quality)
                        }
                    }

                    Toggle("Enable Remote Audio by Default", isOn: $prefs.defaultAudioEnabled)

                    Toggle("Auto-Fit Screen on Connect", isOn: $prefs.autoFitOnConnect)
                } header: {
                    Text("Display & Stream Defaults")
                } footer: {
                    Text("You can also adjust audio, resolution scale, frame rate, and image quality live during any session.")
                }

                Section {
                    Picker("Control Mode", selection: $prefs.inputMode) {
                        ForEach(MobileInputMode.allCases) { mode in
                            Label(mode.title, systemImage: mode.icon).tag(mode)
                        }
                    }
                    if prefs.inputMode == .trackpad {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Cursor Speed")
                                    .font(.subheadline)
                                Spacer()
                                Text(prefs.cursorSpeedLabel)
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Slider(value: $prefs.cursorSpeed, in: 0.5...2.5, step: 0.05)
                        }
                        .padding(.vertical, 2)
                    }
                } header: {
                    Text("Input & Cursor")
                } footer: {
                    Text(prefs.inputMode.summary)
                }

                Section {
                    Toggle("Remember Connected Macs", isOn: $prefs.rememberHosts)
                } header: {
                    Text("History")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .scrollContentBackground(.hidden)
            .background(MobileTheme.background)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("settings.done")
                        .fontWeight(.semibold)
                }
            }
        }
        .tint(MobileTheme.accent)
    }
}
