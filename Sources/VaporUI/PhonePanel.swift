// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(iOS)
import SwiftUI
import VaporMacCore

public extension EnvironmentValues {
    @Entry var phoneSessionPanel: PhonePanels.Visit?
    @Entry var phoneMissionPanels: PhonePanels?
}

public struct PhonePanelSelection: PreferenceKey {
    public static let defaultValue: PhonePanelOffer? = nil
    public static func reduce(value: inout PhonePanelOffer?, nextValue: () -> PhonePanelOffer?) {
        value = value ?? nextValue()
    }
}

/// A layout never selects the Mac document, even if this iPhone already
/// has a different offer of the same kind. Opening the local app is separate.
struct PhoneLayoutGuide: View {
    let tab: ConversationPanel.Tab
    let open: () -> Void

    var body: some View {
        VaporSmoothScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(verbatim: tab.title).font(.headline)
                Text("Shared layout only. This tab has no access to the content on your Mac.")
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("vapor.layout.no-access")
                FieldPageButton("Open " + tab.app.rawValue.capitalized + " on this iPhone", action: open)
                    .buttonStyle(VaporActionButtonStyle())
                    .accessibilityIdentifier("vapor.layout.local")
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Only the active Mac invitation can open a file, folder or article.
struct PhonePanelGuide: View {
    let app: ConversationPanel.App
    let session: Bool
    let offer: PhonePanelOffer?
    let open: () -> Void
    let browser: AnyView?

    var body: some View {
        VaporSmoothScrollView {
            VStack(alignment: .leading, spacing: 10) {
                switch app {
                case .links, .files:
                    if let offer, offer.app == app {
                        Text(verbatim: offer.title)
                            .font(VaporFont.bold(15)).privacySensitive()
                            .accessibilityIdentifier("vapor.panel.offer")
                        Text(verbatim: offer.detail).font(VaporFont.regular(13)).privacySensitive()
                        FieldPageButton(offer.action, action: open)
                            .buttonStyle(VaporActionButtonStyle())
                            .accessibilityIdentifier("vapor.panel.open." + app.rawValue)
                    } else if session {
                        Text("Choose Read summaries in this session and connect to your nearby Mac.")
                        Text(app == .links
                             ? "On the Mac, open a saved article or PDF and share it with this iPhone."
                             : "On the Mac, open Files and share a document, PNG or folder with this iPhone.")
                    } else {
                        Text("Open a session in this Mission to view an item shared by your Mac.")
                    }
                case .browser:
                    if let browser { browser }
                    Text(session
                         ? "Open a tab shared for this session. Pair Vapor Browser in Settings → Computers first."
                         : "Open a session in this Mission to view its shared browser tab.")
                case .music:
                    Text("Open a session to choose a Music project from Files.")
                    if let page = URL(string: "https://vapor.town/music") {
                        Link("Open Vapor Music on the web", destination: page)
                            .buttonStyle(VaporActionButtonStyle())
                            .accessibilityIdentifier("vapor.panel.music.web")
                    }
                case .notes:
                    Text("Start a meeting from the prompt and save its transcript in a session on this iPhone.")
                case .forum:
                    Text("Connect to the computer with this project to read its Forum.")
                case .custom:
                    Text("Reconnect to this conversation to open the installed app.")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
        .font(VaporFont.reading(15))
        .foregroundStyle(VaporTheme.ink)
    }
}

public extension EnvironmentValues {
    /// The simulator supplies a disposable folder for the complete workflow,
    /// including the installed list, editor and subsequent visits to the tab.
    @Entry var phoneApps: NativeAppsClient?
}

/// The local library is read only after the person asks to see installed
/// apps. Opening an item pins a reference for this visit without copying it.
struct PhoneInstalledApps: View {
    @Environment(\.phoneApps) private var library
    let choose: (NativeApp) -> Void
    @State private var requested = false
    @State private var apps: [NativeApp]?
    @State private var failed = false
    @State private var limit = 16

    var body: some View {
        Group {
            if !requested {
                Button(failed ? "Try installed apps again" : "Show installed apps") {
                    requested = true
                }
                .buttonStyle(VaporActionButtonStyle())
                .accessibilityIdentifier("vapor.panel.installed")
            } else if let apps {
                if apps.isEmpty { Text("No apps installed on this iPhone.") }
                ForEach(apps.prefix(limit)) { app in
                    FieldPageButton { choose(app) } label: {
                        HStack(spacing: 8) {
                            VaporGlyphIcon(glyph: .apps, size: 15).accessibilityHidden(true)
                            Text(verbatim: app.view.name).lineLimit(2)
                            Spacer()
                        }.frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(verbatim: app.view.name))
                    .accessibilityIdentifier("vapor.panel.installed.item")
                }
                if apps.count > limit { VaporPageFooter("More apps", limit: $limit, step: 16) }
            } else {
                Text("Reading installed apps…")
            }
        }
        .privacySensitive()
        .task(id: requested) {
            guard requested, apps == nil else { return }
            let result = try? await (library ?? NativeAppsClient()).perform(.list, revision: nil)
            guard !Task.isCancelled else { return }
            if let result { apps = result.apps }
            else { failed = true; requested = false }
        }
    }
}
#endif
