import AppKit
import ScreenSwoopCommon
import SwiftDeskCore
import SwiftUI

enum HomePage: String {
    case connect, host

    func available(hasEmbeddedHost: Bool) -> Self {
        hasEmbeddedHost ? self : .connect
    }
}

struct HomeView: View {
    private enum Field: Hashable { case peerID, password }
    private enum Credential: Equatable { case address(String), deviceID, password }
    private struct EditorRequest: Identifiable {
        let id = UUID()
        var host: SavedHost?
    }

    @Binding var page: HomePage
    let waitingForSession: Bool
    @Binding var peerID: String
    @Binding var password: String
    @Binding var forceRelay: Bool
    @Binding var rememberHost: Bool
    let connect: (_ rememberPassword: Bool) -> Void

    @EnvironmentObject private var core: CoreClient
    @EnvironmentObject private var hosts: SavedHosts
    @EnvironmentObject private var access: HostAccess
    @Environment(\.openSettings) private var openSettings
    @Environment(\.l10n) private var l10n
    @AppStorage("settingsTab") private var settingsTab = SettingsTab.network
    @FocusState private var focusedField: Field?
    @State private var showsConnectionOptions = false
    @State private var showsPassword = false
    @State private var showsConnectPassword = false
    @State private var rememberPasswordOverride: Bool?
    @State private var confirmsForgetPassword = false
    @StateObject private var localNetwork = LocalNetworkAddresses()
    @State private var copied: Credential?
    @State private var search = ""
    @State private var favoritesOnly = false
    @State private var editor: EditorRequest?
    @State private var removingHost: SavedHost?
    @State private var credentialRemovalError: String?
    @State private var confirmsRemoval = false
    @State private var showsPasswordEditor = false
    @State private var newPermanentPassword = ""
    @State private var savingPermanentPassword = false
    @State private var permanentPasswordSaved = false
    @State private var showsInputDevices = false
    @State private var showsReadyPermissions = false
    @State private var showsPausedPermissions = false

    private var hasEmbeddedHost: Bool { core.profile.product.hasEmbeddedHost }
    private var activePage: HomePage { page.available(hasEmbeddedHost: hasEmbeddedHost) }
    private var hostRunning: Bool { core.connected && core.status?.hostRunning == true }
    private var hostingPaused: Bool { core.connected && core.status?.hostingPaused == true }
    private var hostReady: Bool { hostRunning && !hostingPaused && access.isReadyForEmbeddedHost }
    private var target: ConnectionTarget { core.connectionTarget(peerID, forceRelay: forceRelay) }
    private var needsRelay: Bool { target == .deviceID && !core.hasRelay }
    private var matchingHosts: [SavedHost] { hosts.matching(search, favoritesOnly: favoritesOnly) }
    private var account: String { SavedHosts.normalize(peerID) }
    private var savedMac: Bool { hosts.host(for: account) != nil }
    private var hasSavedPassword: Bool { core.savedPasswordAccounts.contains(account) }
    private var usingSavedPassword: Bool { hasSavedPassword && password.isEmpty && !core.passwordRequested }
    private var rememberPassword: Bool {
        (savedMac || rememberHost) && (rememberPasswordOverride ?? hasSavedPassword)
    }

    private func selectPeer(_ value: String) {
        if SavedHosts.normalize(value) != account {
            password = ""
            showsConnectPassword = false
            rememberPasswordOverride = nil
        }
        peerID = value
    }

    private func removePassword(for peer: String) throws {
        try core.forgetPassword(for: peer)
        if account == peer { rememberPasswordOverride = nil }
    }

    private var effectiveDirectAccessPort: String {
        core.directAccessPort.isEmpty ? String(NetworkSettings.defaultDirectAccessPort) : core.directAccessPort
    }

    var body: some View {
        HStack(spacing: 0) {
            if hasEmbeddedHost {
                sidebar
                Divider()
            }
            GeometryReader { geometry in
                ScrollView {
                    VStack(alignment: .leading, spacing: 25) {
                        switch activePage {
                        case .connect:
                            if !hasEmbeddedHost { clientHeader }
                            WorkspaceHeading(title: l10n("A little closer to every Mac."),
                                             subtitle: l10n(core.hasRelay
                                                ? "Use an IP address on the local network or a device ID over the internet."
                                                : "On the same network or VPN, use the IP address shown under Share This Mac."),
                                             sketch: .connect)
                            connectionCard
                            if !core.discoveredHosts.isEmpty {
                                DeskCard {
                                    VStack(alignment: .leading, spacing: 12) {
                                        Text(l10n("Local network discovery")).font(DeskStyle.sectionTitle)
                                        ForEach(core.discoveredHosts) { host in
                                            Button {
                                                selectPeer(host.deviceID)
                                                forceRelay = false
                                                connect(rememberPassword)
                                            } label: {
                                                HStack {
                                                    Label(host.name, systemImage: "desktopcomputer").lineLimit(1)
                                                    Spacer()
                                                    Image(systemName: "arrow.up.right").foregroundStyle(DeskStyle.accent)
                                                }.contentShape(Rectangle())
                                            }.buttonStyle(.plain).disabled(!core.connected || waitingForSession || core.sessionID != nil)
                                        }
                                    }
                                }
                            }
                            savedMacs
                        case .host:
                            if hostingPaused {
                                WorkspaceHeading(eyebrow: l10n("Share This Mac"), title: l10n("Sharing is paused."),
                                                 subtitle: l10n("Turn on incoming connections when you want another Mac or iPad to connect to this Mac."),
                                                 sketch: .share)
                                pausedHostingCard
                                pausedPermissionsDisclosure
                            } else if access.isReadyForEmbeddedHost {
                                WorkspaceHeading(
                                    eyebrow: l10n("Share This Mac"),
                                    title: l10n("Share on your terms."),
                                    subtitle: l10n("Share these only with someone you trust. They’ll enter them in Connect on their device."),
                                    sketch: .share
                                )
                                hostIdentity
                                accessOptionsCard
                                readyPermissionsCard
                            } else {
                                WorkspaceHeading(
                                    eyebrow: l10n("Share This Mac"),
                                    title: l10n("Finish setup to share this Mac."),
                                    subtitle: l10n("Start with Screen Recording below. You can enable remote control separately."),
                                    sketch: .share
                                )
                                HostSetupView(mode: .guided)
                                hostIdentity
                                accessOptionsCard
                            }
                            if !hostingPaused {
                                DeskCard {
                                    hostDisclosure(isExpanded: $showsInputDevices) {
                                        if showsInputDevices { HostInputDevicesView() }
                                    } label: {
                                        Label(l10n("Optional microphone and camera"), systemImage: "video")
                                    }
                                }
                            }
                        }
                    }
                    .padding(geometry.size.width < 660 ? 24 : 34)
                    .frame(maxWidth: 900, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .top)
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .font(DeskStyle.body)
        .tint(DeskStyle.accent)
        .sheet(item: $editor) { request in
            SavedHostEditor(host: request.host).environmentObject(hosts).environmentObject(core)
        }
        .confirmationDialog(l10n("Remove saved Mac?"), isPresented: $confirmsRemoval, presenting: removingHost) { host in
            Button(l10n("Remove %@", host.displayName), role: .destructive) {
                do {
                    try removePassword(for: host.id)
                    hosts.remove(host)
                } catch {
                    credentialRemovalError = error.localizedDescription
                }
            }
            Button(l10n("Cancel"), role: .cancel) {}
        } message: { _ in
            Text(l10n("This removes the saved Mac and its connection password from your keychain."))
        }
        .confirmationDialog(l10n("Forget password?"), isPresented: $confirmsForgetPassword) {
            Button(l10n("Forget password"), role: .destructive) {
                do { try removePassword(for: account) }
                catch { credentialRemovalError = error.localizedDescription }
            }
            Button(l10n("Cancel"), role: .cancel) {}
        } message: {
            Text(l10n("Remove the password for %@ from your keychain and keep the Mac saved?", account))
        }
        .alert(l10n("Couldn’t remove the password."), isPresented: Binding(get: { credentialRemovalError != nil }, set: { if !$0 { credentialRemovalError = nil } })) {
            Button(l10n("OK")) { credentialRemovalError = nil }
        } message: {
            Text(credentialRemovalError ?? "")
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            core.refreshSavedPasswords()
        }
        .onAppear { core.refreshSavedPasswords() }
        .onChange(of: core.sessionReady) { _, ready in
            if ready {
                rememberPasswordOverride = nil
                showsConnectPassword = false
            }
        }
        .task(id: copied) {
            guard copied != nil else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { copied = nil }
        }
        .onChange(of: activePage, initial: true) { _, page in
            showsPassword = false
            showsConnectPassword = false
            copied = nil
            showsPasswordEditor = false
            newPermanentPassword = ""
            permanentPasswordSaved = false
            focusedField = page == .connect && peerID.isEmpty ? .peerID : nil
            if page == .host, core.connected {
                core.refreshDirectAccessState()
            }
        }
        .onChange(of: core.passwordRequested) { _, needsPassword in
            if needsPassword { password = ""; showsConnectPassword = false; focusedField = .password }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                BrandMark()
                    .frame(width: 38, height: 38)
                VStack(alignment: .leading, spacing: 2) {
                    Text(l10n("ScreenSwoop")).font(.system(size: 17, weight: .semibold, design: .rounded))
                    Text(l10n("Your Macs, connected"))
                        .font(DeskStyle.detail).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 18).padding(.top, 22).padding(.bottom, 30)
            navigation(l10n("Connect"), page: .connect)
            navigation(l10n("Share This Mac"), page: .host)
            Spacer()
            VStack(alignment: .leading, spacing: 8) {
                Image(systemName: activePage == .connect && hostingPaused ? "pause.circle" : "hand.raised")
                    .font(.system(size: 16)).foregroundStyle(.secondary)
                Text(l10n(activePage == .connect
                          ? (hostingPaused ? "Incoming connections are paused." : "Made for your next connection.")
                          : "Your Mac. Your permissions."))
                    .fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
                Text(l10n(activePage == .connect
                          ? (hostingPaused
                             ? "Open Share This Mac anytime if you want another device to connect here."
                             : "This Mac doesn’t need screen or control permissions to connect to another one.")
                          : "You can grant, skip or revoke each permission independently."))
                    .font(DeskStyle.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 14).padding(.bottom, 18)
            Divider().padding(.horizontal, 18)
            HStack(spacing: 7) {
                Circle().fill(core.connected ? Color.green : Color.orange).frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text(l10n(core.connected ? "Service connected" : "Service offline"))
                    .font(DeskStyle.detail).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button { openSettings() } label: { Image(systemName: "gearshape").font(.system(size: 13)) }
                    .buttonStyle(.plain).help(l10n("Open ScreenSwoop Settings")).accessibilityLabel(l10n("Settings"))
            }
            .padding(18)
        }
        .frame(width: 222).background(.ultraThinMaterial)
    }

    private func navigation(_ title: String, page target: HomePage) -> some View {
        let selected = activePage == target
        return Button { page = target } label: {
            HStack(spacing: 10) {
                HomePageIcon(page: target)
                    .frame(width: 20, height: 16)
                    .foregroundStyle(selected ? AnyShapeStyle(WorkspaceSketch.gradient) : AnyShapeStyle(.primary))
                Text(title).fontWeight(selected ? .semibold : .medium).lineLimit(1)
                Spacer(minLength: 4)
                if target == .connect, !hosts.hosts.isEmpty {
                    Text("\(hosts.hosts.count)").font(DeskStyle.detail.weight(.medium)).monospacedDigit()
                        .foregroundStyle(selected ? DeskStyle.accent : .secondary)
                }
                if target == .host, core.connected, !hostingPaused, access.snapshot != nil {
                    if !access.isReadyForEmbeddedHost {
                        Image(systemName: "exclamationmark.circle.fill").font(.system(size: 11)).foregroundStyle(.orange)
                            .accessibilityLabel(l10n("Setup needed to share this Mac"))
                    } else if hostRunning {
                        Circle().fill(Color.green).frame(width: 6, height: 6)
                            .accessibilityLabel(l10n("Ready for remote control"))
                    }
                }
            }
            .foregroundStyle(selected ? DeskStyle.accent : .primary)
            .padding(.horizontal, 12).padding(.vertical, 11)
            .background(selected ? DeskStyle.accent.opacity(0.10) : .clear, in: RoundedRectangle(cornerRadius: 9))
            .contentShape(RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain).padding(.horizontal, 12).padding(.bottom, 4)
        .disabled(waitingForSession || core.sessionID != nil)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var connectionCard: some View {
        DeskCard {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.up.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(DeskStyle.accent)
                    Text(l10n("Quick connect")).font(DeskStyle.sectionTitle)
                    Spacer()
                    if let host = hosts.host(for: peerID), !host.name.isEmpty {
                        Text(host.displayName).font(DeskStyle.detail).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 14) {
                        addressField.frame(minWidth: 190)
                        passwordField.frame(minWidth: 180)
                    }
                    VStack(alignment: .leading, spacing: 14) { addressField; passwordField }
                }
                .textFieldStyle(.roundedBorder).controlSize(.large)
                if waitingForSession {
                    VStack(alignment: .leading, spacing: 9) {
                        HStack(spacing: 10) {
                            ProgressView().controlSize(.small)
                            Text(core.sessionReady ? l10n("Waiting for the remote screen…") : l10n("Connecting to %@…", peerID))
                                .lineLimit(1)
                            Spacer()
                            Button(l10n("Cancel")) { core.closeSession() }.keyboardShortcut(.cancelAction)
                        }
                        if core.sessionReady {
                            Text(l10n("If no picture appears, check Screen Recording permission on the remote Mac under Share This Mac."))
                                .font(DeskStyle.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 14) {
                            rememberOptions.fixedSize()
                            Spacer(minLength: 0)
                            connectButtons.fixedSize()
                        }
                        VStack(alignment: .leading, spacing: 12) {
                            rememberOptions
                            HStack { Spacer(); connectButtons }
                        }
                    }
                }
                if let message = core.lastError, !message.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.circle")
                        Text(l10n.message(message)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        Spacer(minLength: 0)
                        if !core.connected { Button(l10n("Reconnect")) { core.connect() } }
                    }
                    .font(DeskStyle.detail).foregroundStyle(core.passwordRequested ? Color.secondary : Color.orange)
                } else if !core.connected {
                    HStack {
                        Text(l10n("Starting ScreenSwoop…"))
                            .font(DeskStyle.detail).foregroundStyle(.secondary)
                        Spacer()
                        Button(l10n("Reconnect")) { core.connect() }
                    }
                }
                if !core.hasRelay && !needsRelay {
                    Divider()
                    HStack(spacing: 8) {
                        Image(systemName: "globe")
                        Text(l10n("Connecting over the internet?"))
                        Spacer(minLength: 6)
                        relaySetupButton
                    }
                    .font(DeskStyle.detail).foregroundStyle(.secondary)
                } else if core.hasRelay && target != .direct {
                    Divider()
                    connectionOptions
                }
            }
        }
    }

    private var rememberOptions: some View {
        HStack(spacing: 14) {
            if savedMac {
                Label(l10n("Mac saved"), systemImage: "checkmark.circle")
                    .foregroundStyle(.secondary)
            } else {
                Toggle(l10n("Remember this Mac"), isOn: $rememberHost)
                    .help(l10n("Save this Mac after connecting."))
            }
            if usingSavedPassword {
                Button(l10n("Forget password…")) { confirmsForgetPassword = true }
                    .buttonStyle(.link)
            } else {
                Toggle(l10n(hasSavedPassword ? "Update saved password" : "Remember password"), isOn: Binding(
                    get: { rememberPassword },
                    set: { rememberPasswordOverride = $0 }
                ))
                .disabled(account.isEmpty || (!savedMac && !rememberHost))
                .help(l10n("Save the password in your keychain after connecting."))
            }
        }
        .toggleStyle(.checkbox)
    }

    private var connectButtons: some View {
        HStack(spacing: 14) {
            if core.sessionID != nil {
                Button(l10n("Cancel")) { core.closeSession() }.keyboardShortcut(.cancelAction)
            }
            Button { connect(rememberPassword) } label: {
                HStack(spacing: 8) {
                    Text(l10n(core.passwordRequested ? "Try Again" : "Connect"))
                    Image(systemName: "arrow.up.right").font(.system(size: 10, weight: .semibold))
                }.frame(minWidth: 90)
            }
            .buttonStyle(.borderedProminent).controlSize(.large).keyboardShortcut(.defaultAction)
            .disabled(!canSubmitQuickConnect)
        }
    }

    private var connectionOptions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    showsConnectionOptions.toggle()
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: showsConnectionOptions ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                        .accessibilityHidden(true)
                    Text(l10n(forceRelay ? "Connection options · ID relay" : "Connection options"))
                        .fontWeight(.medium)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(l10n(showsConnectionOptions ? "Expanded" : "Collapsed"))

            if showsConnectionOptions {
                Toggle(l10n("Always use a relay for device IDs"), isOn: $forceRelay).toggleStyle(.checkbox)
                Text(l10n("Remembered for saved Macs."))
                    .font(DeskStyle.detail).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(waitingForSession)
    }

    private var relaySetupButton: some View {
        Button(l10n("Set Up Relay…")) {
            settingsTab = .network
            openSettings()
        }
        .buttonStyle(.link)
        .foregroundStyle(DeskStyle.accent)
        .font(DeskStyle.detail.weight(.medium))
    }

    private var addressField: some View {
        let label = l10n(core.hasRelay ? "Device ID / IP address" : "IP address")
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(label).fontWeight(.medium)
                Spacer(minLength: 4)
                if !SavedHosts.normalize(peerID).isEmpty && !needsRelay {
                    Text(l10n(target.label)).font(DeskStyle.detail).foregroundStyle(DeskStyle.accent)
                }
            }
            TextField(label, text: Binding(get: { peerID }, set: selectPeer), prompt: Text(l10n(core.hasRelay ? "Enter an ID or address" : "e.g. 192.168.1.105")))
                .font(DeskStyle.body.monospacedDigit()).focused($focusedField, equals: .peerID)
                .disabled(waitingForSession || core.sessionID != nil)
            if needsRelay {
                Text(l10n("Set up a relay to connect by device ID."))
                    .font(DeskStyle.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                relaySetupButton
            }
        }
    }

    private var canSubmitQuickConnect: Bool {
        core.connected && !needsRelay && !SavedHosts.normalize(peerID).isEmpty && (!core.passwordRequested || !password.isEmpty)
    }

    private var passwordField: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(l10n("Connection password")).fontWeight(.medium)
            HStack(spacing: 6) {
                ConnectionPasswordField(
                    prompt: usingSavedPassword ? "••••••••  " + l10n("Saved") : l10n("Password, if needed"),
                    text: $password,
                    revealed: showsConnectPassword && !usingSavedPassword,
                    isFocused: Binding(
                        get: { focusedField == .password },
                        set: { isFocused in
                            if isFocused {
                                focusedField = .password
                            } else if focusedField == .password {
                                focusedField = nil
                            }
                        }
                    ),
                    onSubmit: {
                        if canSubmitQuickConnect { connect(rememberPassword) }
                    }
                )
                .disabled(waitingForSession)
                .onChange(of: usingSavedPassword) { _, usingSaved in
                    if usingSaved { showsConnectPassword = false }
                }
                if usingSavedPassword {
                    Image(systemName: "key.fill")
                        .foregroundStyle(DeskStyle.accent)
                        .frame(width: 24, height: 24)
                        .accessibilityLabel(l10n("Password saved"))
                } else {
                    Button {
                        showsConnectPassword.toggle()
                    } label: {
                        Image(systemName: showsConnectPassword ? "eye.slash" : "eye")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.plain)
                    .disabled(waitingForSession)
                    .help(l10n(showsConnectPassword ? "Hide password" : "Show password"))
                    .accessibilityLabel(l10n(showsConnectPassword ? "Hide password" : "Show password"))
                }
            }
            Text(l10n(usingSavedPassword ? "The saved password will be used." : "Enter the current password from the remote Mac."))
                .font(DeskStyle.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var savedMacs: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Text(l10n("Saved Macs")).font(DeskStyle.sectionTitle)
                Text("\(hosts.hosts.count)").font(DeskStyle.detail).foregroundStyle(.secondary)
                Spacer()
                Button { editor = EditorRequest() } label: { Label(l10n("Add Mac"), systemImage: "plus") }
                    .disabled(waitingForSession || core.sessionID != nil)
            }
            if !hosts.hosts.isEmpty {
                HStack(spacing: 12) {
                    HStack(spacing: 7) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.tertiary)
                        TextField(l10n("Search by name, ID or address"), text: $search).textFieldStyle(.plain)
                        if !search.isEmpty {
                            Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).foregroundStyle(.tertiary).accessibilityLabel(l10n("Clear search"))
                        }
                    }
                    .padding(9).background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
                    Picker(l10n("Saved Mac filter"), selection: $favoritesOnly) {
                        Text(l10n("All")).tag(false)
                        Text(l10n("Favorites")).tag(true)
                    }.pickerStyle(.segmented).labelsHidden().fixedSize(horizontal: true, vertical: false)
                }
            }
            if matchingHosts.isEmpty {
                emptyHosts
                if hasEmbeddedHost, hosts.hosts.isEmpty {
                    shareThisMacPrompt
                }
            } else {
                DeskCard(padding: 0) {
                    LazyVStack(spacing: 0) {
                        ForEach(matchingHosts) { host in
                            savedHostRow(host)
                            if host.id != matchingHosts.last?.id { Divider().padding(.leading, 66) }
                        }
                    }
                }
                Text(l10n("Saved IDs and addresses stay on this Mac."))
                    .font(DeskStyle.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var emptyHosts: some View {
        VStack(spacing: 9) {
            Image(systemName: hosts.hosts.isEmpty ? "desktopcomputer" : "magnifyingglass")
                .font(.system(size: 28, weight: .ultraLight)).foregroundStyle(DeskStyle.accent.opacity(0.7)).padding(.bottom, 3)
            Text(l10n(hosts.hosts.isEmpty ? "Your Macs will feel right at home." : "No matching Macs")).fontWeight(.medium)
            Text(l10n(hosts.hosts.isEmpty ? "Add a Mac now, or remember one after your first connection."
                 : favoritesOnly && search.isEmpty ? "Star a saved Mac to keep it close." : "Try a different name, ID or address."))
                .font(DeskStyle.detail).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if hosts.hosts.isEmpty {
                Button(l10n("Add Your First Mac")) { editor = EditorRequest() }.padding(.top, 5)
            } else {
                Button(l10n("Show All Macs")) { search = ""; favoritesOnly = false }.buttonStyle(.link).padding(.top, 5)
            }
        }
        .padding(.vertical, 28).frame(maxWidth: .infinity)
        .background(.primary.opacity(0.018), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(DeskStyle.border, style: StrokeStyle(lineWidth: 1, dash: [4, 4])))
    }

    private func savedHostRow(_ host: SavedHost) -> some View {
        let route = core.connectionTarget(host.id, forceRelay: host.forceRelay)
        return HStack(spacing: 13) {
            Image(systemName: "desktopcomputer").font(.system(size: 20, weight: .light)).foregroundStyle(DeskStyle.accent)
                .frame(width: 36, height: 40).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(host.displayName).fontWeight(.medium).lineLimit(1)
                    if core.savedPasswordAccounts.contains(host.id) {
                        Image(systemName: "key.fill").font(.system(size: 10)).foregroundStyle(.secondary)
                            .accessibilityLabel(l10n("Password saved")).help(l10n("Password saved"))
                    }
                    if host.favorite {
                        Image(systemName: "star.fill").font(.system(size: 9)).foregroundStyle(.orange).accessibilityLabel(l10n("Favorite"))
                    }
                }
                HStack(spacing: 6) {
                    Text(host.id).monospacedDigit().lineLimit(1).truncationMode(.middle)
                    Text("·")
                    Text(l10n(route.label))
                }
                .font(DeskStyle.detail).foregroundStyle(.secondary)
                Text(host.lastConnected.map {
                    l10n("Last connected %@", $0.formatted(.relative(presentation: .named).locale(l10n.locale)))
                } ?? l10n("Not connected yet"))
                    .font(DeskStyle.detail).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if route == .deviceID && !core.hasRelay {
                relaySetupButton
            } else {
                Button(l10n("Connect")) { selectPeer(host.id); forceRelay = host.forceRelay; connect(rememberPassword) }
                    .disabled(!core.connected || waitingForSession || core.sessionID != nil)
                    .accessibilityLabel(l10n("Connect to %@", host.displayName))
            }
            Menu {
                Button(l10n("Use in Quick Connect")) { selectPeer(host.id); forceRelay = host.forceRelay; focusedField = .password }
                Button(l10n(host.favorite ? "Remove from Favorites" : "Add to Favorites")) { hosts.toggleFavorite(host) }
                Button(l10n("Edit Mac…")) { editor = EditorRequest(host: host) }
                Button(l10n("Copy ID or Address")) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(host.id, forType: .string) }
                Divider()
                Button(l10n("Remove…"), role: .destructive) { removingHost = host; confirmsRemoval = true }
            } label: { Image(systemName: "ellipsis").frame(width: 16, height: 24) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .disabled(waitingForSession || core.sessionID != nil).accessibilityLabel(l10n("Options for %@", host.displayName))
        }
        .padding(.horizontal, 17).padding(.vertical, 15)
    }

    private var clientHeader: some View {
        HStack(spacing: 10) {
            BrandMark().frame(width: 28, height: 28)
            Text(l10n("ScreenSwoop")).font(.system(size: 17, weight: .semibold, design: .rounded))
            Spacer(minLength: 12)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    Text(l10n("Want to access this Mac remotely?")).foregroundStyle(.secondary)
                    learnMore
                }.fixedSize()
                learnMore
            }
            Divider().frame(height: 15).padding(.horizontal, 4)
            Button { openSettings() } label: {
                Image(systemName: "gearshape").font(.system(size: 15))
            }
            .buttonStyle(.plain)
            .help(l10n("Open ScreenSwoop Settings"))
            .accessibilityLabel(l10n("Settings"))
        }
        .font(DeskStyle.detail)
    }

    private var learnMore: some View {
        Link(destination: core.profile.hostHelpURL) {
            HStack(spacing: 3) {
                Text(l10n("Learn More"))
                Image(systemName: "arrow.up.right").imageScale(.small)
            }
        }
        .accessibilityIdentifier("connect.host-help")
        .help(l10n("Want to access this Mac remotely?"))
    }

    private var shareThisMacPrompt: some View {
        HStack(spacing: 12) {
            Image(systemName: "desktopcomputer")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(DeskStyle.accent)
                .accessibilityHidden(true)
            Text(l10n("Want to control this Mac from another Mac or iPad?"))
                .font(DeskStyle.detail)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button(l10n("Set Up Share This Mac")) { page = .host }
                .buttonStyle(.link)
                .font(DeskStyle.detail.weight(.medium))
                .disabled(waitingForSession || core.sessionID != nil)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 12))
    }

    private var pausedHostingCard: some View {
        DeskCard {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 12) {
                    Image(systemName: "pause.circle")
                        .font(.system(size: 22, weight: .light))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(l10n("Allow incoming connections")).font(DeskStyle.sectionTitle)
                        Text(l10n("While paused, this Mac does not accept remote or Direct IP connections. You can still connect to other Macs."))
                            .font(DeskStyle.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 12)
                    StatusBadge(title: l10n("Hosting paused"), color: .secondary)
                }
                if let error = core.hostPreferenceError {
                    Label(l10n.message(error), systemImage: "exclamationmark.circle")
                        .font(DeskStyle.detail).foregroundStyle(.orange)
                }
                HStack {
                    Button(l10n("Enable Sharing")) {
                        core.setIncomingEnabled(true)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(!core.connected || core.status?.hostPreferences == nil || core.savingHostPreference)
                    .accessibilityIdentifier("host.incoming-connections")
                    Spacer()
                }
                .padding(.leading, 34)
            }
        }
    }

    private func hostDisclosure<Content: View, Header: View>(
        isExpanded: Binding<Bool>,
        @ViewBuilder content: @escaping () -> Content,
        @ViewBuilder label: () -> Header
    ) -> some View {
        DisclosureGroup(isExpanded: isExpanded) {
            content().padding(.top, 14)
        } label: {
            // On macOS the native disclosure triangle handles only its own clicks.
            label()
                .fontWeight(.medium)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.18)) { isExpanded.wrappedValue.toggle() }
                }
        }
    }

    private var pausedPermissionsDisclosure: some View {
        hostDisclosure(isExpanded: $showsPausedPermissions) {
            HostSetupView(mode: .full)
        } label: {
            Text(l10n("View permissions for this Mac")).foregroundStyle(.secondary)
        }
    }

    private var readyPermissionsCard: some View {
        DeskCard {
            VStack(alignment: .leading, spacing: 14) {
                hostReadiness
                Divider()
                hostDisclosure(isExpanded: $showsReadyPermissions) {
                    HostSetupView(mode: .full)
                } label: {
                    Text(l10n("Permissions"))
                }
            }
        }
    }

    private var hostReadiness: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: access.snapshot?.readyForControl == true && hostRunning ? "checkmark.shield" : "shield.lefthalf.filled")
                    .font(.system(size: 23, weight: .light))
                    .foregroundStyle(access.snapshot?.readyForControl == true && hostRunning ? Color.green : DeskStyle.accent).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text(l10n(!hostRunning ? "Host service is unavailable" : access.snapshot?.summary ?? "Checking this Mac’s access…"))
                        .fontWeight(.semibold)
                    if !hostRunning && core.directAccessEnabled != false {
                        Text(l10n("Reconnect the service to receive connections."))
                            .font(DeskStyle.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { capabilityBadges }
                VStack(alignment: .leading, spacing: 6) { capabilityBadges }
            }
        }
    }

    @ViewBuilder
    private var capabilityBadges: some View {
        ForEach(HostPermission.allCases) { permission in
            let allowed = core.connected && access.snapshot?.granted(permission) == true
            let unknown = !core.connected || access.snapshot == nil
            let title = permission == .screenRecording ? "Screen" : "Control"
            let state = unknown ? "Unknown" : allowed ? "Allowed" : "Off"
            StatusBadge(title: l10n("%@: %@", l10n(title), l10n(state)), color: allowed ? .green : .secondary,
                        icon: allowed ? "checkmark.circle.fill" : "circle.fill")
        }
    }

    private var hostIdentity: some View {
        DeskCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text(l10n("Connect to this Mac")).font(DeskStyle.sectionTitle)
                    Spacer()
                    if hostReady {
                        StatusBadge(
                            title: l10n("Ready for remote control"),
                            color: .green,
                            icon: "checkmark.circle.fill"
                        )
                    } else {
                        StatusBadge(title: l10n(core.status?.hostStatusTitle ?? "Host stopped"),
                                    color: hostRunning && !hostingPaused ? .green : .secondary)
                    }
                }
                HStack {
                    Text(l10n("Allow incoming connections")).accessibilityHidden(true)
                    Spacer(minLength: 16)
                    Toggle(l10n("Allow incoming connections"), isOn: Binding(
                        get: { core.connected && core.status?.hostPreferences?.incomingEnabled == true },
                        set: { core.setIncomingEnabled($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .accessibilityIdentifier("host.incoming-connections")
                }
                .disabled(!core.connected || core.status?.hostPreferences == nil || core.savingHostPreference)
                if let error = core.hostPreferenceError {
                    Label(l10n.message(error), systemImage: "exclamationmark.circle")
                        .font(DeskStyle.detail).foregroundStyle(.orange)
                }
                if core.connected, let snapshot = access.snapshot, !snapshot.screenRecording {
                    Label(l10n("Allow Screen Recording above so remote devices can see your screen."), systemImage: "info.circle")
                        .font(DeskStyle.detail).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                Divider()
                localAccess
                Divider()
                internetAccess
                if core.hasRelay && hostRunning && showsTemporaryPassword {
                    Divider()
                    credential(l10n("Temporary password"), value: core.status?.temporaryPassword ?? "", kind: .password)
                    Text(l10n("Use the same password for both connection methods."))
                        .font(DeskStyle.detail).foregroundStyle(.secondary)
                }
                if core.status?.approveMode == "click" {
                    Label(l10n("This Mac uses manual approval, which isn’t available yet. Enable password access in Security Settings."), systemImage: "exclamationmark.circle")
                        .font(DeskStyle.detail).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var showsTemporaryPassword: Bool { core.status?.hostPreferences?.passwordMode != .permanent }

    private func addressMenu(_ current: LocalNetworkAddresses.InterfaceAddress) -> some View {
        Menu {
            Picker(l10n("IP address"), selection: Binding(
                get: { current.address },
                set: { localNetwork.selectedIP = $0 }
            )) {
                ForEach(localNetwork.addresses) { item in
                    let suffix = item == localNetwork.addresses.first ? " · " + l10n("Default") : ""
                    Text(verbatim: "\(item.displayName)   \(item.address)\(suffix)").tag(item.address)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Text(verbatim: current.displayName).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: 175, alignment: .leading)
        }
        .menuStyle(.borderlessButton)
        .font(DeskStyle.detail)
        .foregroundStyle(DeskStyle.accent)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel(l10n("Other IP addresses"))
        .accessibilityValue(current.displayName)
    }

    private var localAccess: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(l10n("Local network"), systemImage: "point.3.connected.trianglepath.dotted").fontWeight(.semibold)
            if core.directAccessEnabled == false {
                HStack {
                    Text(l10n("Direct IP access is off. Turn it on to accept connections."))
                        .font(DeskStyle.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button(l10n("Enable Direct IP")) { core.setDirectAccessEnabled(true) }
                        .disabled(!core.connected || core.savingDirectAccess)
                }
            } else if !hostRunning {
                Text(core.hostServiceError.map { l10n.message($0) } ?? l10n(core.connectingToCore ? "Starting ScreenSwoop…" : "Host stopped"))
                    .font(DeskStyle.detail).foregroundStyle(.secondary)
            } else if let current = localNetwork.current {
                let port = UInt16(core.directAccessPort) ?? SwiftDeskProtocol.defaultPort
                let endpoint = LocalNetworkAddresses.endpoint(current.address, port: port)
                let stack = current.isIPv6 ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
                                           : AnyLayout(HStackLayout(alignment: .top, spacing: 18))
                stack {
                    VStack(alignment: .leading, spacing: 6) {
                        credential(l10n("IP address"), value: endpoint, kind: .address(endpoint))
                        if localNetwork.addresses.count > 1 { addressMenu(current) }
                    }
                    if !core.hasRelay && showsTemporaryPassword {
                        if !current.isIPv6 { Rectangle().fill(DeskStyle.border).frame(width: 1, height: 60) }
                        credential(l10n("Temporary password"), value: core.status?.temporaryPassword ?? "", kind: .password)
                    }
                }
                if !core.hasRelay {
                    Text(l10n("Connect to this Mac by IP address over your local network or VPN."))
                        .font(DeskStyle.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text(l10n("No IP address available. Connect to a local network or VPN."))
                    .font(DeskStyle.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear {
            if core.isPreview { localNetwork.update(SettingsSnapshot.networkAddresses) }
            else { localNetwork.start() }
        }
        .onDisappear { localNetwork.stop() }
    }

    private var internetAccess: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(l10n("Internet"), systemImage: "globe").fontWeight(.semibold)
                Spacer()
                if !core.hasRelay {
                    Text(l10n("Not configured")).font(DeskStyle.detail).foregroundStyle(.secondary)
                } else {
                    switch core.hostRelayStatus {
                    case .online: StatusBadge(title: l10n("Relay online"), color: .green)
                    case .connecting: StatusBadge(title: l10n("Connecting to relay…"))
                    case .offline: StatusBadge(title: l10n("Relay offline"), color: .orange)
                    }
                }
            }
            if core.hasRelay {
                credential(l10n("Device ID"), value: core.status?.id ?? "", kind: .deviceID)
            } else {
                HStack {
                    Text(l10n("To connect by device ID over the internet, set up the same relay on both devices."))
                        .font(DeskStyle.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 12)
                    relaySetupButton
                }
            }
        }
    }

    private func copyButton(_ value: String, kind: Credential) -> some View {
        let title: String
        switch kind {
        case .address: title = "Copy IP Address"
        case .deviceID: title = "Copy Device ID"
        case .password: title = "Copy Temporary Password"
        }
        let copyTitle = l10n(copied == kind ? "Copied" : title)
        return Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value, forType: .string)
            copied = kind
        } label: { Image(systemName: copied == kind ? "checkmark" : "doc.on.doc") }
        .help(copyTitle).accessibilityLabel(copyTitle).buttonStyle(.borderless)
        .disabled(value.isEmpty || !core.connected)
    }

    private func credential(_ title: String, value: String, kind: Credential) -> some View {
        let isPassword = kind == .password
        let hidden = isPassword && (!showsPassword || !core.connected)
        let displayed = !core.connected || value.isEmpty ? "—" : hidden ? "••••••" : value
        return VStack(alignment: .leading, spacing: 6) {
            Text(title).foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Text(displayed).font(.system(size: 23, weight: .medium, design: .monospaced))
                    .textSelection(.enabled).lineLimit(2).minimumScaleFactor(0.65)
                    .accessibilityLabel(hidden && !value.isEmpty ? l10n("Hidden password") : displayed)
                if isPassword {
                    let revealTitle = l10n(showsPassword ? "Hide password" : "Show password")
                    Button { showsPassword.toggle() } label: { Image(systemName: showsPassword ? "eye.slash" : "eye") }
                        .help(revealTitle).accessibilityLabel(revealTitle)
                        .disabled(value.isEmpty || !core.connected)
                }
                copyButton(value, kind: kind)
            }.buttonStyle(.borderless)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var accessOptionsCard: some View {
        DeskCard {
            VStack(alignment: .leading, spacing: 16) {
                Text(l10n("Access options")).font(DeskStyle.sectionTitle)

                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .center, spacing: 12) {
                        Image(systemName: "key.horizontal").font(.system(size: 17)).foregroundStyle(.secondary)
                            .frame(width: 24)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(l10n("Unattended access")).fontWeight(.medium)
                            Text(l10n(core.status?.permanentPasswordSet == true
                                      ? "A permanent connection password is set."
                                      : "Set a permanent password to connect to your own Macs anytime."))
                                .font(DeskStyle.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        Button(l10n(showsPasswordEditor
                                    ? "Cancel"
                                    : core.status?.permanentPasswordSet == true ? "Change" : "Set Password")) {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                showsPasswordEditor.toggle()
                                if !showsPasswordEditor {
                                    newPermanentPassword = ""
                                } else {
                                    permanentPasswordSaved = false
                                }
                            }
                        }
                        .disabled(!core.connected)
                    }

                    if showsPasswordEditor {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 8) {
                                ConnectionPasswordField(
                                    prompt: l10n("New permanent password"),
                                    text: $newPermanentPassword,
                                    contentType: .newPassword,
                                    onSubmit: savePermanentPassword
                                )
                                .disabled(savingPermanentPassword)
                                Button(l10n("Save"), action: savePermanentPassword)
                                    .buttonStyle(.borderedProminent)
                                    .disabled(newPermanentPassword.isEmpty || !core.connected || savingPermanentPassword)
                                if savingPermanentPassword { ProgressView().controlSize(.small) }
                            }
                            HStack {
                                Text(l10n("Separate from your macOS login password."))
                                    .font(DeskStyle.detail).foregroundStyle(.secondary)
                                Spacer()
                                Button(l10n("Security Settings…")) {
                                    settingsTab = .security
                                    openSettings()
                                }
                                .buttonStyle(.link)
                                .font(DeskStyle.detail)
                            }
                        }
                        .padding(.leading, 36)
                    } else if permanentPasswordSaved {
                        Label(l10n("Permanent password saved"), systemImage: "checkmark.circle.fill")
                            .font(DeskStyle.detail).foregroundStyle(.green)
                            .padding(.leading, 36)
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .center, spacing: 12) {
                        Image(systemName: "network").font(.system(size: 17)).foregroundStyle(.secondary)
                            .frame(width: 24)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(l10n("Direct IP Access")).fontWeight(.medium)
                            Text(core.directAccessEnabled == true
                                 ? l10n("Accepts direct connections over your local network or VPN (UDP %@).", effectiveDirectAccessPort)
                                 : l10n("Allow connections by IP address over your local network or VPN."))
                                .font(DeskStyle.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 12)
                        Toggle(l10n("Direct IP Access"), isOn: Binding(
                            get: { core.directAccessEnabled == true },
                            set: { core.setDirectAccessEnabled($0) }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .disabled(!core.connected || core.directAccessEnabled == nil || core.savingDirectAccess)
                    }
                    if let error = core.directAccessError {
                        Label(l10n.message(error), systemImage: "exclamationmark.circle")
                            .font(DeskStyle.detail).foregroundStyle(.orange)
                            .padding(.leading, 36)
                    }
                    HStack {
                        Spacer()
                        Button(l10n("Network Settings…")) {
                            settingsTab = .network
                            openSettings()
                        }
                        .buttonStyle(.link)
                        .font(DeskStyle.detail)
                    }
                }
            }
        }
    }

    private func savePermanentPassword() {
        guard !newPermanentPassword.isEmpty, core.connected, !savingPermanentPassword else { return }
        savingPermanentPassword = true
        permanentPasswordSaved = false
        core.setPermanentPassword(newPermanentPassword) { success in
            savingPermanentPassword = false
            guard success else { return }
            newPermanentPassword = ""
            permanentPasswordSaved = true
            withAnimation(.easeInOut(duration: 0.16)) {
                showsPasswordEditor = false
            }
        }
    }
}

private struct SavedHostEditor: View {
    let host: SavedHost?
    @EnvironmentObject private var core: CoreClient
    @EnvironmentObject private var hosts: SavedHosts
    @Environment(\.dismiss) private var dismiss
    @Environment(\.l10n) private var l10n
    @State private var name = ""
    @State private var peerID = ""
    @State private var relay = false
    @State private var favorite = false
    @FocusState private var focused: Bool
    private var target: ConnectionTarget { core.connectionTarget(peerID, forceRelay: relay) }
    private var needsRelay: Bool { host == nil && target == .deviceID && !core.hasRelay }
    private var duplicate: Bool { host == nil && hosts.host(for: peerID) != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 12) {
                Image(systemName: "desktopcomputer").font(.system(size: 26, weight: .light)).foregroundStyle(DeskStyle.accent)
                VStack(alignment: .leading, spacing: 4) {
                    Text(l10n(host == nil ? "Keep a Mac close." : "Edit saved Mac")).font(.title2.weight(.semibold))
                    Text(l10n("Give the Mac a name you’ll recognize.")).foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(l10n("Name")).fontWeight(.medium)
                    TextField(l10n("e.g. Studio Mac mini"), text: $name).focused($focused)
                }
                VStack(alignment: .leading, spacing: 6) {
                    let label = l10n(core.hasRelay || host != nil ? "Device ID / IP address" : "IP address")
                    Text(label).fontWeight(.medium)
                    TextField(label, text: $peerID, prompt: Text(l10n(core.hasRelay ? "Enter an ID or address" : "e.g. 192.168.1.105")))
                        .disabled(host != nil).monospacedDigit()
                    if needsRelay {
                        Text(l10n("Set up a relay to connect by device ID."))
                            .font(DeskStyle.detail).foregroundStyle(.secondary)
                    } else if duplicate {
                        Text(l10n("This ID or address is already saved. Edit the existing Mac from its options menu."))
                            .font(DeskStyle.detail).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Toggle(l10n("Add to Favorites"), isOn: $favorite)
                if core.hasRelay && target != .direct {
                    Toggle(l10n("Always use a relay for device IDs"), isOn: $relay)
                }
            }
            .textFieldStyle(.roundedBorder).controlSize(.large).toggleStyle(.checkbox)
            Text(l10n("Select “Remember password” when connecting to save it in your keychain."))
                .font(DeskStyle.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack {
                Button(l10n("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(l10n(host == nil ? "Add Mac" : "Save Changes")) {
                    hosts.save(id: peerID, name: name, forceRelay: target == .deviceID && relay, favorite: favorite); dismiss()
                }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(SavedHosts.normalize(peerID).isEmpty || duplicate || needsRelay)
            }
        }
        .padding(28).frame(width: 410).font(DeskStyle.body).tint(DeskStyle.accent)
        .onAppear {
            name = host?.name ?? ""; peerID = host?.id ?? ""; relay = host?.forceRelay ?? false; favorite = host?.favorite ?? false; focused = true
        }
    }
}
