// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import SwiftUI

/// The connection manager can disappear and be reopened independently of the viewers.
struct ContentView: View {
    @EnvironmentObject private var core: CoreClient
    @EnvironmentObject private var hosts: SavedHosts
    @EnvironmentObject private var access: HostAccess
    @EnvironmentObject private var remoteWindows: RemoteWindows
    @Environment(\.l10n) private var l10n
    @AppStorage("homePage") private var homePage = HomePage.connect
    @AppStorage(OnboardingPolicy.storageKey) private var onboardingCompleted = false
    @AppStorage("peerID") private var previousPeerID = ""
    @AppStorage("rememberConnections") private var rememberHost = true
    @State private var peerID = ""
    @State private var password = ""
    @State private var forceRelay = false

    private var showsWelcome: Bool {
        core.profile.product.hasEmbeddedHost
            && !CommandLine.arguments.contains("--local-test")
            && OnboardingPolicy.shouldShow(
                completed: onboardingCompleted,
                hasSavedHosts: !hosts.hosts.isEmpty,
                previousPeerID: previousPeerID,
                hostReadyForControl: access.snapshot?.readyForControl == true
            )
    }

    var body: some View {
        Group {
            if showsWelcome {
                WelcomeView { choice in
                    handleOnboardingChoice(choice)
                }
            } else {
                HomeView(
                    page: $homePage, peerID: $peerID, password: $password,
                    forceRelay: $forceRelay, rememberHost: $rememberHost,
                    connect: beginConnection
                )
            }
        }
        .frame(minWidth: 800, minHeight: 560)
        .toolbar {
            if !showsWelcome {
                ToolbarItem(placement: .principal) {
                    let page = homePage.available(hasEmbeddedHost: core.profile.product.hasEmbeddedHost)
                    Text(l10n(page == .connect ? "Connect" : "Share This Mac"))
                        .font(DeskStyle.body.weight(.medium)).foregroundStyle(.secondary)
                }
            }
        }
        .modifier(HostInputUpdatePrompts())
        .onAppear {
            if peerID.isEmpty { peerID = previousPeerID }
            if let host = hosts.host(for: peerID) { forceRelay = host.forceRelay }
            if core.profile.product.hasEmbeddedHost,
               !onboardingCompleted,
               (!hosts.hosts.isEmpty || !previousPeerID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                onboardingCompleted = true
            }
            if !core.isPreview { core.connect() }
            if core.profile.product.hasEmbeddedHost, !core.isPreview { access.refresh() }
            #if DEBUG
            if core.profile.product.hasEmbeddedHost, CommandLine.arguments.contains("--local-test") {
                remoteWindows.open(RemoteConnectionRequest(
                    peer: "127.0.0.1", password: "", forceRelay: false, recordHost: false,
                    rememberPassword: false, useSavedPassword: false
                ), core: core, hosts: hosts)
            }
            #endif
        }
        .onChange(of: hosts.hosts) { previous, current in
            let id = SavedHosts.normalize(previousPeerID)
            if previous.contains(where: { $0.id == id }), !current.contains(where: { $0.id == id }) {
                previousPeerID = ""
            }
        }
        .onChange(of: core.connected) { _, connected in
            guard core.profile.product.hasEmbeddedHost else { return }
            if connected { access.refresh() } else { access.disconnected() }
        }
        .onChange(of: access.snapshot) { _, snapshot in
            if !onboardingCompleted, snapshot?.readyForControl == true {
                onboardingCompleted = true
            }
        }
    }

    private func handleOnboardingChoice(_ choice: OnboardingChoice) {
        guard core.profile.product.hasEmbeddedHost else { return }
        onboardingCompleted = true
        switch choice {
        case .connectOnly:
            homePage = .connect
            core.setIncomingEnabled(false)
        case .shareThisMac:
            homePage = .host
            core.setIncomingEnabled(true)
            access.expanded = .screenRecording
        case .both:
            homePage = .connect
        }
    }

    private func beginConnection(rememberPassword: Bool) {
        let id = SavedHosts.normalize(peerID)
        guard !id.isEmpty, core.connected else { return }
        let target = core.connectionTarget(id, forceRelay: forceRelay)
        guard target != .deviceID || core.hasRelay || remoteWindows.contains(id) else { return }
        let saved = hosts.host(for: id) != nil
        let request = RemoteConnectionRequest(
            peer: id, password: password, forceRelay: target == .deviceID && forceRelay,
            recordHost: rememberHost || saved, rememberPassword: rememberPassword,
            useSavedPassword: saved || core.savedPasswordAccounts.contains(id)
        )
        peerID = id
        password = ""
        remoteWindows.open(request, core: core, hosts: hosts)
    }
}
