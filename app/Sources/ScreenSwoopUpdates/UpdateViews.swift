// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import ScreenSwoopCommon
import SwiftUI

struct UpdateStrings {
    private let bundle: Bundle?
    private let locale: Locale

    static var current: Self {
        let value = UserDefaults.standard.string(forKey: AppLanguage.storageKey) ?? ""
        return Self(Localization(AppLanguage(rawValue: value) ?? .system))
    }

    init(_ localization: Localization) {
        let language = localization.language.rawValue
        let resources = Bundle.main.url(forResource: "Updates", withExtension: "strings", subdirectory: "en.lproj") != nil
            ? Bundle.main : Bundle.module
        let url = resources.url(forResource: language, withExtension: "lproj")
            ?? resources.url(forResource: language.lowercased(), withExtension: "lproj")
        bundle = url.flatMap(Bundle.init(url:))
        locale = localization.locale
    }

    func callAsFunction(_ key: String, _ arguments: String...) -> String {
        let value = bundle?.localizedString(forKey: key, value: key, table: "Updates") ?? key
        return String(format: value, locale: locale, arguments: arguments)
    }
}

public struct UpdateCommands: Commands {
    @AppStorage(AppLanguage.storageKey) private var language = AppLanguage.system
    let controller: UpdateController
    public init(_ controller: UpdateController) { self.controller = controller }

    public var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button(UpdateStrings(Localization(language))("Check for Updates…")) {
                controller.checkManually()
            }
        }
    }
}

public struct UpdateSettings: View {
    @Environment(\.l10n) private var localization
    @ObservedObject private var controller: UpdateController

    public init(_ controller: UpdateController) { self.controller = controller }

    public var body: some View {
        let text = UpdateStrings(localization)
        HStack {
            VStack(alignment: .leading, spacing: 5) {
                Toggle(text("Automatically check for updates"), isOn: $controller.automatic)
                if let date = controller.lastCheck {
                    Text(text("Last checked %@", date.formatted(date: .abbreviated, time: .shortened)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button(text("Check for Updates…")) { controller.checkManually() }
        }
    }
}

struct UpdatePanel: View {
    @ObservedObject var controller: UpdateController
    @Environment(\.l10n) private var localization
    private var text: UpdateStrings { UpdateStrings(localization) }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .top, spacing: 16) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().frame(width: 64, height: 64)
                VStack(alignment: .leading, spacing: 7) {
                    switch controller.phase {
                    case .checking:
                        heading(text("Checking for updates…"))
                        ProgressView().controlSize(.small)
                    case .current:
                        heading(text("You’re up to date"))
                        Text(text("ScreenSwoop %@ is the latest version available.", controller.current))
                    case .available(let release):
                        heading(text("ScreenSwoop %@ is available", release.version))
                        Text(text("You have version %@. The download is %@.", controller.current,
                                  ByteCountFormatter.string(fromByteCount: release.size, countStyle: .file)))
                        Link(text("Release Notes"), destination: release.notesURL)
                    case .downloading(let release, let progress):
                        heading(text("Downloading %@…", release.version))
                        ProgressView(value: progress)
                        Text(progress.formatted(.percent)).monospacedDigit()
                    case .installing:
                        heading(text("Installing update…"))
                        ProgressView().controlSize(.small)
                    case .verifying:
                        heading(text("Verifying update…"))
                        ProgressView().controlSize(.small)
                    case .ready(let release):
                        heading(text("Ready to install %@", release.version))
                        Text(text("ScreenSwoop will quit and reopen. Save your work before continuing."))
                    case .failed(let failure):
                        heading(text("Update unavailable"))
                        Text(message(failure))
                        Link(text("View Releases"), destination: Release.releases)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            actions
        }
        .padding(24)
        .frame(width: 488, alignment: .leading)
    }

    private func heading(_ label: String) -> some View {
        Text(label).font(.headline)
    }

    @ViewBuilder private var actions: some View {
        switch controller.phase {
        case .installing: EmptyView()
        case .available(let release):
            ViewThatFits(in: .horizontal) {
                HStack { choices(release) }
                VStack(alignment: .trailing) { choices(release) }.frame(maxWidth: .infinity, alignment: .trailing)
            }
        case .ready(let release):
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let busy = controller.hasSessions
                VStack(alignment: .trailing, spacing: 12) {
                    if busy { Text(text("End all remote sessions before installing the update.")).foregroundStyle(.secondary) }
                    HStack {
                        Spacer()
                        dismiss("Cancel")
                        Button(text("Install and Restart")) { controller.install(release) }
                            .keyboardShortcut(.defaultAction).disabled(busy)
                    }
                }
            }
        default:
            HStack {
                Spacer()
                switch controller.phase {
                case .current:
                    Button(text("Done")) { controller.close() }.keyboardShortcut(.defaultAction)
                case .failed(let failure):
                    dismiss("Done")
                    if failure == .download || failure == .check || failure == .verification {
                        Button(text("Try Again")) { controller.check() }.keyboardShortcut(.defaultAction)
                    }
                default:
                    dismiss("Cancel")
                }
            }
        }
    }

    @ViewBuilder private func choices(_ release: Release) -> some View {
        Button(text("Skip This Version")) { controller.skip(release) }
        Spacer(minLength: 0)
        dismiss("Remind Me Later")
        Button(text("Download Update")) { controller.download(release) }.keyboardShortcut(.defaultAction)
    }

    private func dismiss(_ key: String) -> some View {
        Button(text(key)) { controller.close() }.keyboardShortcut(.cancelAction)
    }

    private func message(_ failure: UpdateFailure) -> String {
        switch failure {
        case .check: text("Couldn’t check for updates. Check your connection and try again.")
        case .unpublished: text("No published update was found on GitHub.")
        case .requiresOS(let os): text("This update requires macOS %@ or later.", os)
        case .download: text("Couldn’t download the update. Check your connection and try again.")
        case .verification: text("The update failed verification. Your app was left unchanged.")
        case .manualInstall: text("Automatic installation requires a Developer ID build in a writable location. You can install the update manually from GitHub.")
        case .installation: text("Couldn’t install the update. Download the disk image from GitHub and install it manually.")
        }
    }
}
