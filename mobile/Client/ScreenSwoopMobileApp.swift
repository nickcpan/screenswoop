import SwiftUI
import SwiftDeskClient

@main
struct ScreenSwoopMobileApp: App {
    var body: some Scene {
        WindowGroup { MobileRootView() }
    }
}

struct MobileRootView: View {
    @StateObject private var session = MobileSession()
    @StateObject private var prefs = MobilePreferences()
    @AppStorage("mobile.lastAddress") private var savedAddress = ""
    @AppStorage("mobile.clientID") private var clientID = ""
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @FocusState private var focus: Field?
    @State private var address = ""
    @State private var password = ""
    @State private var code = ""
    @State private var showPassword = false
    @State private var savedPasswordKey: String?
    @State private var passwordChoice: Bool?
    @State private var passwordsNeedingRetry: Set<String> = []
    @State private var updatingCredential = false
    @State private var credentialError: String?
    @State private var forceRelay = false
    @State private var activeAddress = ""
    @State private var showSettings = false
    @State private var searchQuery = ""
    @State private var favoritesOnly = false
    @State private var renamingHost: MobileSavedHost?
    @State private var renameDraft = ""

    private enum Field { case address, password, verification }

    private var targetKind: MobileTargetKind {
        MobileTargetKind.classify(address)
    }

    private var credentialKey: String { MobileConnectionCredentials.key(for: address) }
    private var hasSavedPassword: Bool { savedPasswordKey == credentialKey }
    private var canUseSavedPassword: Bool {
        hasSavedPassword && !passwordsNeedingRetry.contains(credentialKey)
    }
    private var canRememberPassword: Bool {
        targetKind != .empty && (prefs.rememberHosts || prefs.host(for: address) != nil)
    }
    private var isConnecting: Bool {
        session.phase == .connecting || session.phase == .authenticating || session.phase == .verification
    }

    private var hasRelay: Bool {
        prefs.server.relayConfiguration != nil
    }

    private var targetRequiresRelaySetup: Bool {
        requiresRelaySetup(for: address, kind: targetKind)
    }

    private var connectsLocallyByDeviceID: Bool {
        targetKind == .peerID && !(hasRelay && forceRelay) && session.discoveredHost(for: address) != nil
    }

    private var usesRelay: Bool {
        hasRelay && targetKind == .peerID && !connectsLocallyByDeviceID
    }

    private var filteredHosts: [MobileSavedHost] {
        prefs.matchingHosts(query: searchQuery, favoritesOnly: favoritesOnly)
    }

    var body: some View {
        Group {
            if session.showsDesktop {
                RemoteDesktopSurface(session: session, prefs: prefs)
                    .ignoresSafeArea()
                    .statusBarHidden(true)
            } else {
                connectScreen
            }
        }
        .sheet(isPresented: $showSettings) {
            MobileSettingsView(prefs: prefs)
        }
        .alert("Rename Mac", isPresented: Binding(
            get: { renamingHost != nil },
            set: { if !$0 { renamingHost = nil } }
        )) {
            TextField("Display name", text: $renameDraft)
            Button("Save") {
                if let host = renamingHost {
                    prefs.rename(host, to: renameDraft)
                }
                renamingHost = nil
            }
            Button("Cancel", role: .cancel) { renamingHost = nil }
        } message: {
            if let host = renamingHost {
                Text("Give \(host.subtitleAddress) a memorable label.")
            }
        }
        .alert("Saved password", isPresented: Binding(
            get: { credentialError != nil },
            set: { if !$0 { credentialError = nil } }
        )) {
            Button("OK", role: .cancel) { credentialError = nil }
        } message: {
            Text(credentialError ?? "")
        }
        .onAppear {
            if address.isEmpty {
                selectAddress(!savedAddress.isEmpty ? savedAddress : (prefs.hosts.first?.id ?? ""))
            }
            if let existing = prefs.host(for: address) {
                forceRelay = existing.forceRelay
            }
            if clientID.isEmpty { clientID = UUID().uuidString }
        }
        .onChange(of: prefs.lanDiscoveryEnabled, initial: true) { _, enabled in
            session.setLANDiscovery(enabled)
        }
        .task(id: credentialKey) {
            await refreshSavedPassword()
        }
        .onChange(of: session.phase) { _, phase in
            if phase == .verification {
                code = ""
                focus = .verification
            } else if case .failed = phase, session.needsPasswordRetry {
                passwordsNeedingRetry.insert(MobileConnectionCredentials.key(for: activeAddress))
                password = ""
                showPassword = false
                focus = .password
            }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                session.handleDidEnterBackground()
            case .active:
                session.handleDidBecomeActive()
            case .inactive:
                break
            @unknown default:
                break
            }
        }
        .tint(MobileTheme.accent)
    }

    @ViewBuilder
    private var connectScreen: some View {
        if #available(iOS 26, *), UIDevice.current.userInterfaceIdiom == .pad {
            // Let the navigation bar negotiate space with iPad window controls.
            NavigationStack {
                connectionContent(inlineHeader: false)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            brand.fixedSize().dynamicTypeSize(...DynamicTypeSize.xLarge)
                        }
                            .sharedBackgroundVisibility(.hidden)
                        ToolbarItem(placement: .topBarTrailing) {
                            settingsButton.frame(maxWidth: 140, alignment: .trailing)
                        }
                            .sharedBackgroundVisibility(.hidden)
                    }
            }
        } else {
            connectionContent(inlineHeader: true)
        }
    }

    private func connectionContent(inlineHeader: Bool) -> some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= 700 && !dynamicTypeSize.isAccessibilitySize
            ScrollView {
                VStack(alignment: .leading, spacing: wide ? 28 : 20) {
                    if inlineHeader {
                        HStack(spacing: 8) {
                            brand
                            Spacer(minLength: 4)
                            settingsButton
                        }
                    }
                    connectionHeading(wide: wide)
                    connectCard(wide: wide)
                    savedHostsPanel
                }
                .frame(maxWidth: wide ? 820 : 540)
                .padding(.horizontal, wide ? 36 : 18)
                .padding(.top, wide ? 24 : 8)
                .padding(.bottom, 32)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .background(MobileTheme.background.ignoresSafeArea())
    }

    private var brand: some View {
        HStack(spacing: 8) {
            Image("BrandMark")
                .resizable()
                .scaledToFit()
                .frame(width: 32, height: 32)
                .accessibilityHidden(true)
            Text("ScreenSwoop")
                .font(.system(.headline, design: .rounded, weight: .semibold))
                .layoutPriority(1)
        }
    }

    private var settingsButton: some View {
        Button {
            showSettings = true
        } label: {
            HStack(spacing: 10) {
                if !dynamicTypeSize.isAccessibilitySize {
                    Text(prefs.server.badgeSummary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Image(systemName: "gearshape")
                    .font(.body.weight(.medium))
                    .frame(width: 36, height: 36)
                    .background(MobileTheme.cardFill, in: Circle())
                    .overlay(Circle().strokeBorder(MobileTheme.cardBorder))
            }
            .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Settings")
        .accessibilityValue(prefs.server.badgeSummary)
        .accessibilityIdentifier("connection.settings")
    }

    private func connectionHeading(wide: Bool) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            let title = Text("Connect to a Mac.")
                .font(.system(wide ? .largeTitle : .title, design: .rounded, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    title
                    MobileConnectionSketch()
                }
                HStack(spacing: 8) {
                    title
                    MobileConnectionSketch()
                        .scaleEffect(0.8)
                        .frame(width: 92, height: 31)
                }
                title
            }
            Text("Find your password in “Share This Mac”.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func connectCard(wide: Bool) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            if session.phase == .verification || session.phase == .authenticating {
                verificationForm
            } else {
                addressForm(wide: wide)
            }

            if case let .failed(message) = session.phase {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .font(.subheadline)
                            .padding(.top, 1)
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if shouldSuggestForceRelay(for: message) {
                        Divider().overlay(Color.orange.opacity(0.22))
                        VStack(alignment: .leading, spacing: 8) {
                            Text("If a direct connection fails, try your configured relay.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Button {
                                forceRelay = true
                                connect()
                            } label: {
                                Label("Retry with Force Relay", systemImage: "arrow.triangle.2.circlepath")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(MobileTheme.accent)
                            .controlSize(.small)
                            .disabled(!canConnect)
                            .accessibilityIdentifier("connection.retryForceRelay")
                        }
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.11), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.orange.opacity(0.28)))
                .accessibilityIdentifier("connection.error")
            }
        }
        .padding(wide ? 24 : 18)
        .deskCard()
    }

    private func addressForm(wide: Bool) -> some View {
        let fields = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 18))
                          : AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
        return VStack(alignment: .leading, spacing: 16) {
            fields {
                addressField
                passwordField
            }

            if hasRelay && targetKind == .peerID {
                Toggle(isOn: $forceRelay) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Force Relay")
                            .font(.subheadline.weight(.medium))
                        Text("Use your relay even when the Mac is on the local network.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(isConnecting)
            }

            if session.phase == .connecting {
                HStack(spacing: 12) {
                    ProgressView()
                        .tint(MobileTheme.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(usesRelay ? "Connecting via \(prefs.server.badgeSummary)…" : "Connecting directly…")
                            .font(.subheadline.weight(.medium))
                        Text(MobileTargetKind.normalize(address))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Cancel") { session.close() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                .padding(14)
                .background(MobileTheme.fieldFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else {
                let actions = wide ? AnyLayout(HStackLayout(spacing: 20))
                                   : AnyLayout(VStackLayout(spacing: 10))
                actions {
                    Button {
                        showSettings = true
                    } label: {
                        HStack(spacing: 9) {
                            Image(systemName: "slider.horizontal.3")
                                .foregroundStyle(MobileTheme.accent)
                            Text(prefs.streamSummary)
                                .monospacedDigit()
                            if !wide { Spacer(minLength: 4) }
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                        }
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stream settings")
                    .accessibilityValue(prefs.streamSummary)

                    if wide { Spacer(minLength: 0) }

                    Button(action: connect) {
                        HStack(spacing: 8) {
                            Text("Connect")
                            Image(systemName: "arrow.up.right")
                                .font(.subheadline.weight(.semibold))
                        }
                    }
                    .buttonStyle(ConnectButtonStyle())
                    .frame(maxWidth: wide ? 164 : .infinity)
                    .disabled(!canConnect)
                    .accessibilityIdentifier("connection.connect")
                }
                if !hasRelay && !targetRequiresRelaySetup {
                    Divider()
                    HStack(spacing: 6) {
                        Image(systemName: "globe")
                        Text("Connecting over the internet?")
                        Spacer(minLength: 4)
                        relaySetupButton
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var relaySetupButton: some View {
        Button {
            focus = nil
            showSettings = true
        } label: {
            Text("Configure Relay")
                .font(.footnote.weight(.semibold))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(MobileTheme.accent)
        .accessibilityIdentifier("connection.configureRelay")
    }

    private var addressField: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(hasRelay ? "Address or Device ID" : "IP address")
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 4)
                if targetKind != .empty {
                    Text(connectsLocallyByDeviceID ? "Local Network" : targetKind.label)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(MobileTheme.accent)
                }
            }
            HStack(spacing: 4) {
                TextField(hasRelay ? "LAN IP or Device ID" : "LAN or VPN IP address", text: Binding(
                    get: { address },
                    set: { selectAddress($0) }
                ))
                    .textContentType(.URL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focus, equals: .address)
                    .submitLabel(.next)
                    .onSubmit {
                        guard !targetRequiresRelaySetup else { return }
                        focus = .password
                    }
                    .accessibilityIdentifier("connection.address")
                    .disabled(isConnecting)
                if !address.isEmpty && !isConnecting {
                    Button {
                        selectAddress("")
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .padding(.trailing, -12)
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear address")
                }
            }
            .deskField(focused: focus == .address)
            if targetRequiresRelaySetup {
                Text("Configure your ScreenSwoop Relay server in Settings to connect by Device ID.")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("connection.relayRequired")
            } else {
                Text(hasRelay
                     ? "Use a LAN IP or hostname locally, or a Device ID over the internet."
                     : "Use a LAN or VPN IP address or a hostname.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if targetRequiresRelaySetup { relaySetupButton }
        }
    }

    private var passwordField: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Connection password")
                .font(.subheadline.weight(.semibold))
            HStack(spacing: 4) {
                Group {
                    if showPassword {
                        TextField("Enter password", text: $password, prompt: passwordPrompt)
                    } else {
                        SecureField("Enter password", text: $password, prompt: passwordPrompt)
                    }
                }
                .textContentType(.password)
                .keyboardType(.asciiCapable)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focus, equals: .password)
                .submitLabel(.go)
                .onSubmit(connect)
                .accessibilityIdentifier("connection.password")
                .disabled(isConnecting)
                if !password.isEmpty {
                    Button {
                        showPassword.toggle()
                    } label: {
                        Image(systemName: showPassword ? "eye.slash" : "eye")
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .padding(.trailing, -12)
                    .buttonStyle(.plain)
                    .accessibilityLabel(showPassword ? "Hide password" : "Show password")
                }
            }
            .deskField(focused: focus == .password)
            if hasSavedPassword {
                Text(canUseSavedPassword ? "Saved password · Leave blank to use it" : "Saved password · Enter the password to retry")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Forget saved password", role: .destructive) {
                    removePassword(for: address)
                }
                .font(.footnote)
                .disabled(isConnecting || updatingCredential)
            }
            if canRememberPassword && (!canUseSavedPassword || !password.isEmpty) {
                Toggle(hasSavedPassword ? "Update saved password" : "Remember password", isOn: Binding(
                    get: { passwordChoice ?? hasSavedPassword },
                    set: { passwordChoice = $0 }
                ))
                .font(.subheadline)
                .disabled(isConnecting)
                .accessibilityIdentifier("connection.rememberPassword")
            }
        }
    }

    private var passwordPrompt: Text {
        canUseSavedPassword ? Text(verbatim: "••••••••") : Text("Enter password")
    }

    private var verificationForm: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Two-Factor Verification Code")
                    .font(.subheadline.weight(.semibold))
                TextField("6-digit code", text: $code)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .font(.title3.monospaced())
                    .focused($focus, equals: .verification)
                    .deskField(focused: focus == .verification)
            }
            if let message = session.verificationError {
                Text(message).font(.footnote).foregroundStyle(.red)
            }
            if session.phase == .authenticating {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Verifying…").font(.subheadline)
                }
            } else {
                Button {
                    session.verify(code)
                } label: {
                    Text("Verify")
                }
                .buttonStyle(ConnectButtonStyle())
                .disabled(code.utf8.count != 6)
            }
            Button("Cancel") { session.close() }
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    private var savedHostsPanel: some View {
        let hosts = filteredHosts
        return VStack(alignment: .leading, spacing: 14) {
            if prefs.lanDiscoveryEnabled && !session.discoveredHosts.isEmpty {
                Text("Local Network").font(.headline)
                ForEach(session.discoveredHosts) { host in
                    Button {
                        selectAddress(host.deviceID, forceRelay: false)
                        if canConnect { connect() } else { focus = .password }
                    } label: {
                        HStack {
                            Image(systemName: "desktopcomputer").foregroundStyle(MobileTheme.accent)
                            VStack(alignment: .leading) {
                                Text(host.name).lineLimit(1)
                            }
                            Spacer()
                            Image(systemName: "arrow.up.right").foregroundStyle(MobileTheme.accent)
                        }
                        .padding(16)
                        .deskCard()
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled(isConnecting)
                }
            }
            HStack(spacing: 10) {
                Text("Saved Macs")
                    .font(.headline.weight(.semibold))
                if !prefs.hosts.isEmpty {
                    Text("\(prefs.hosts.count)")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if prefs.hosts.contains(where: \.favorite) {
                    Button {
                        withAnimation(.snappy(duration: 0.2)) { favoritesOnly.toggle() }
                    } label: {
                        Label("Favorites", systemImage: favoritesOnly ? "star.fill" : "star")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(favoritesOnly ? MobileTheme.accent : .secondary)
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                }
            }

            if prefs.hosts.count >= 4 {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Search Macs…", text: $searchQuery)
                        .font(.subheadline)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                .deskField()
            }

            if hosts.isEmpty {
                HStack(spacing: 14) {
                    Image(systemName: prefs.hosts.isEmpty ? "desktopcomputer" : "magnifyingglass")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(emptyHostsMessage)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
                .deskCard()
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(hosts) { host in
                        savedHostRow(host)
                        if host.id != hosts.last?.id {
                            Divider().padding(.leading, 60)
                        }
                    }
                }
                .deskCard()
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
        }
    }

    private var emptyHostsMessage: LocalizedStringKey {
        if !prefs.hosts.isEmpty { return "No matching Macs." }
        return prefs.rememberHosts
            ? "Macs you connect to will appear here."
            : "Turn on “Remember Connected Macs” in Settings to save Macs here."
    }

    private func savedHostRow(_ host: MobileSavedHost) -> some View {
        let isSelected = MobileTargetKind.normalize(address).caseInsensitiveCompare(host.subtitleAddress) == .orderedSame
        let needsRelay = requiresRelaySetup(for: host.id, kind: host.kind)
        return Button {
            selectAddress(host.id, forceRelay: host.forceRelay)
            focus = needsRelay ? .address : .password
        } label: {
            HStack(spacing: 14) {
                Image(systemName: "desktopcomputer")
                    .font(.title3)
                    .foregroundStyle(MobileTheme.accent)
                    .frame(width: 30)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(host.displayName)
                            .font(.body.weight(.medium))
                            .lineLimit(1)
                        if host.favorite {
                            Image(systemName: "star.fill")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                    }
                    HStack(spacing: 6) {
                        if host.displayName != host.subtitleAddress {
                            Text(host.subtitleAddress).lineLimit(1).truncationMode(.middle)
                        }
                        Text(hasRelay && host.kind == .peerID && host.forceRelay ? "Relay" : host.kind.label)
                        if needsRelay {
                            Text("Relay required")
                                .foregroundStyle(.orange)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .layoutPriority(1)
                Spacer(minLength: 0)
                if let last = host.lastConnected {
                    ViewThatFits(in: .horizontal) {
                        Text(last, style: .relative)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Color.clear.frame(width: 0, height: 0)
                    }
                }
                Image(systemName: "arrow.up.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(MobileTheme.accent)
            }
            .padding(16)
            .background(isSelected ? MobileTheme.selection : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isConnecting || updatingCredential)
        .contextMenu {
            Button {
                prefs.toggleFavorite(host)
            } label: {
                Label(host.favorite ? "Remove Favorite" : "Favorite", systemImage: host.favorite ? "star.slash" : "star")
            }
            Button {
                renameDraft = host.name
                renamingHost = host
            } label: {
                Label("Rename", systemImage: "pencil")
            }
            if hasRelay && host.kind == .peerID {
                Button {
                    prefs.toggleForceRelay(host)
                } label: {
                    Label(host.forceRelay ? "Allow Direct QUIC" : "Always Use Relay", systemImage: "arrow.triangle.branch")
                }
            }
            Divider()
            Button(role: .destructive) {
                removePassword(for: host.id, removing: host)
            } label: {
                Label("Remove", systemImage: "trash")
            }
        }
    }

    private var canConnect: Bool {
        targetKind != .empty
            && !targetRequiresRelaySetup
            && (!password.isEmpty || canUseSavedPassword)
            && !updatingCredential
            && (session.phase == .idle || isConnectionFailure)
    }

    private var isConnectionFailure: Bool {
        if case .failed = session.phase { return true }
        return false
    }

    private func requiresRelaySetup(for address: String, kind: MobileTargetKind) -> Bool {
        !hasRelay && kind == .peerID && session.discoveredHost(for: address) == nil
    }

    private func shouldSuggestForceRelay(for message: String) -> Bool {
        guard hasRelay, targetKind == .peerID, !forceRelay else { return false }
        let lower = message.lowercased()
        let nonTransportMarkers = [
            "password", "offline", "does not exist", "key mismatch", "license",
            "screen recording", "verification", "denied", "rejected",
        ]
        if nonTransportMarkers.contains(where: { lower.contains($0) }) {
            return false
        }
        return lower.contains("closed the connection")
            || lower.contains("timed out")
            || lower.contains("stopped responding")
            || lower.contains("handshake")
            || lower.contains("couldn’t reach")
            || lower.contains("couldn't reach")
    }

    private func connect() {
        guard canConnect else { return }
        focus = nil
        let target = MobileTargetKind.normalize(address)
        let relay = hasRelay && targetKind == .peerID && forceRelay
        let rememberPassword = canRememberPassword && (passwordChoice ?? hasSavedPassword)
        activeAddress = target
        session.connect(
            address: target,
            password: password,
            clientID: clientID,
            server: prefs.server,
            forceRelay: relay,
            fps: prefs.effectiveFPS,
            quality: prefs.imageQuality,
            audioEnabled: prefs.defaultAudioEnabled
        ) { hostname, enteredCredential in
            prefs.recordConnection(address: target, hostname: hostname, forceRelay: relay)
            if prefs.host(for: target) != nil {
                savedAddress = target
                if rememberPassword, let enteredCredential {
                    savePassword(enteredCredential, for: target)
                }
            }
            password = ""
            passwordChoice = nil
            showPassword = false
            code = ""
            focus = nil
        }
    }

    private func selectAddress(_ newAddress: String, forceRelay: Bool? = nil) {
        let targetChanged = credentialKey != MobileConnectionCredentials.key(for: newAddress)
        address = newAddress
        if targetChanged {
            password = ""
            passwordChoice = nil
            showPassword = false
            savedPasswordKey = nil
            if isConnectionFailure { session.close() }
        }
        if let forceRelay {
            self.forceRelay = forceRelay
        } else if targetChanged {
            self.forceRelay = prefs.host(for: newAddress)?.forceRelay ?? false
        }
    }

    private func refreshSavedPassword() async {
        let target = address
        let key = credentialKey
        guard !key.isEmpty, prefs.host(for: target) != nil else { return }
        let exists = (try? await MobileConnectionCredentials.shared.exists(for: target)) == true
        guard !Task.isCancelled, credentialKey == key, prefs.host(for: target) != nil else { return }
        savedPasswordKey = exists ? key : nil
    }

    private func savePassword(_ credential: ConnectionCredential, for target: String) {
        updatingCredential = true
        Task {
            defer { updatingCredential = false }
            do {
                try await MobileConnectionCredentials.shared.save(credential, for: target)
                let key = MobileConnectionCredentials.key(for: target)
                passwordsNeedingRetry.remove(key)
                if credentialKey == key { savedPasswordKey = key }
            } catch {
                credentialError = String(localized: "Couldn’t save the connection password.")
            }
        }
    }

    private func removePassword(for target: String, removing host: MobileSavedHost? = nil) {
        guard !updatingCredential else { return }
        updatingCredential = true
        Task {
            defer { updatingCredential = false }
            do {
                try await MobileConnectionCredentials.shared.remove(for: target)
                let key = MobileConnectionCredentials.key(for: target)
                passwordsNeedingRetry.remove(key)
                if credentialKey == key {
                    savedPasswordKey = nil
                    passwordChoice = nil
                }
                if let host {
                    prefs.remove(host)
                    if MobileConnectionCredentials.key(for: savedAddress) == key { savedAddress = "" }
                }
            } catch {
                credentialError = String(localized: "Couldn’t forget the saved password.")
            }
        }
    }
}

private struct ConnectButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(enabled ? Color.white : MobileTheme.accent.opacity(0.84))
            .frame(maxWidth: .infinity, minHeight: 48)
            .background(enabled ? MobileTheme.action : MobileTheme.selection,
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}
