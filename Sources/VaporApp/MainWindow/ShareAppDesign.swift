// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporTabLink
import VaporUI

/// A person can offer one exact app design or one reviewed tab layout.
/// Each code has its own purpose and shares no library, summary or original.
// spec[impl app.panel.custom] spec[impl session.content.relay-opt-in]
struct ShareAppDesign: View {
    let store: PoolStore
    let model: MainWindowModel
    let task: TaskRecord
    enum Item {
        case design(PanelAppProposal)
        case layout(FieldSubject, NearbyPanelLayout)

        var subject: FieldSubject {
            switch self {
            case .design(let app): app.subject
            case .layout(let subject, _): subject
            }
        }

        var tabs: NearbyPanelLayout? {
            if case .layout(_, let tabs) = self { return tabs }
            return nil
        }
    }

    let item: Item
    let panel: ConversationPanel
    let source: ConversationPanelSource
    let current: @MainActor () -> Bool

    struct Selection: Equatable {
        let generation: UInt64
        let session: PairedQuestionSession
        let subject: FieldSubject
        let panel: ConversationPanel
    }

    @State private var reviewed: Selection?
    private var reviewing: Bool { reviewed != nil }
    private var selection: Selection? {
        guard selected != nil else { return nil }
        return Selection(generation: source.generation, session: PairedQuestionSession(task),
                         subject: item.subject, panel: panel)
    }
    private var layout: Bool { item.tabs != nil }
    private var id: String { layout ? "vapor.panel.layout" : "vapor.panel.design" }
    @State private var failed = false
    @State private var visit: UUID?
    @State private var access: SharedChapterAccess?
    @State private var host: NearbyHistoryHost?
    @State private var image: CGImage?

    private var selected: SharedChapterScope? {
        guard NSApp.isActive, current(), store.isMainWindowOpen, store.isSignedInToCloud,
              store.sessionsCurrent, !store.selectionNeedsSessionList, !store.state.subscriptionRequired,
              store.connectionGeneration == source.generation, !model.sessionsCovered,
              model.selection == task.hostIdentity, model.panelSelection == task.hostIdentity,
              SessionIdentity.same(source.host, store.confirmedApprovalHost),
              SessionIdentity.same(source.host, task.hostId),
              let scope = SharedChapterScope(task), let row = scope.resolve(in: store.state),
              PairedQuestionSession(task) == PairedQuestionSession(row),
              FieldSubject(row, mode: store.client.mode, hosts: store.accountPresentation.hosts) == item.subject
        else { return nil }
        return scope
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let image {
                Text(layout
                    ? "In this session on iPhone, tap New tab, then Scan tabs. Tap this code within two minutes."
                    : "In this session on your iPhone, tap New tab, then Scan app design. Tap this code within two minutes.")
                Image(decorative: image, scale: 1)
                    .interpolation(.none).resizable().scaledToFit().frame(maxWidth: 180)
                    .padding(16).background(.white).accessibilityLabel(layout ? "One-time tab layout code" : "One-time app design code")
            } else if host != nil {
                Text(layout
                    ? "Sharing this layout with one iPhone. Stop sharing to withdraw it before the phone saves a copy."
                    : "Sharing the design with one iPhone. Stop to withdraw it before the phone saves a copy.")
            } else if visit != nil {
                Text(layout ? "Checking the tabs…" : "Checking the suggested app…")
            } else if reviewing {
                if let tabs = item.tabs {
                    PanelLayoutApproval(tabs: tabs, allow: allow, cancel: { stop() })
                } else {
                    Text("Share the name, layout and fields for two minutes with one iPhone using the same Vapor login and Wi-Fi. This stops other nearby session sharing. The phone can save the design. Your items stay here.")
                    Button("Show design code", action: allow)
                        .accessibilityIdentifier(id + ".allow")
                }
            } else if selected != nil {
                if failed { Text("Sharing ended. Check the session and try a new code.") }
                Button(layout ? "Share tabs with iPhone…" : "Share design with iPhone…") { reviewed = selection }
                    .accessibilityIdentifier(id + ".share")
            }
            if reviewing && (!layout || visit != nil) {
                Button(visit == nil ? "Cancel" : "Stop sharing") { stop() }
                    .accessibilityIdentifier(id + ".stop")
            }
        }
        .font(VaporFont.reading(12))
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
        .fixedSize(horizontal: false, vertical: true)
        .privacySensitive()
        .task(id: visit) { [visit] in
            if let visit, !Task.isCancelled { await start(visit) }
        }
        .onChange(of: selection) { _, value in
            if let reviewed, value != reviewed { stop(failed: true) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in stop() }
        .onDisappear { stop() }
    }

    private func allow() {
        guard let reviewed, reviewed == selection, visit == nil, let scope = selected,
              (try? CloudHostLinker.requirePerson()) != nil else { stop(failed: true); return }
        let id = UUID()
        store.chapterAccess?.revoke()
        let grant = SharedChapterAccess(scope: scope) { if visit == id { stop(failed: true) } }
        access = grant
        store.chapterAccess = grant
        model.chapterAccess = grant
        visit = id
    }

    private func stop(failed: Bool = false) {
        visit = nil
        image = nil
        reviewed = nil
        self.failed = failed
        access?.revoke()
        access = nil
        host?.onClose = nil
        host?.close()
        host = nil
    }

    private func start(_ id: UUID) async {
        guard visit == id, let grant = access else { return }
        do {
            guard let scope = selected, let token = store.cloudToken else { throw CancellationError() }
            let owner = try await store.client.fetchCurrentDeviceUserId(token: token)
            let binding = try layout
                ? NearbyPanelReview.binding(scope, subject: item.subject, owner: owner)
                : NearbyAppDesign.binding(scope, subject: item.subject, owner: owner)
            @MainActor func allowed() -> Bool {
                visit == id && reviewed != nil && reviewed == selection && selected == scope && store.chapterAccess === grant &&
                    model.chapterAccess === grant && SessionIdentity.same(store.cloudToken, token)
            }
            @MainActor func fresh() async throws -> ConversationPanel {
                try CloudHostLinker.requirePerson()
                return try await source.read(item.subject)
            }
            let read: NearbyHistoryHost.Read = { index in
                guard index == nil else { throw CancellationError() }
                switch item {
                case .design(let proposal):
                    return try await NearbyAppDesign.page(proposal, panel: panel, current: allowed, fresh: fresh)
                case .layout(let subject, _):
                    return try await NearbyPanelReview.page(panel, subject: subject, current: allowed, fresh: fresh)
                }
            }
            _ = try await read(nil)
            let sharing = try NearbyHistoryHost(appDesignBinding: binding, onClose: {
                if visit == id { stop(failed: true) }
            }, read: read)
            let prefix = layout ? NearbyPanelReview.prefix : ""
            guard allowed(), let code = sharing.code, let picture = ShareChapterHistory.render(prefix + code) else {
                sharing.close()
                throw CancellationError()
            }
            sharing.onOpen = { if visit == id { image = nil } }
            host = sharing
            image = picture
        } catch {
            if visit == id { stop(failed: true) }
        }
    }
}

struct PanelLayoutApproval: View {
    let tabs: NearbyPanelLayout
    let allow: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Share these names, positions, pins, and selection with one iPhone on the same Vapor login and Wi-Fi. The phone can keep this layout. Custom apps and content stay here. This stops other nearby session sharing.")
            NearbyPanelContents(tabs)
            Button("Show tab code", action: allow)
                .accessibilityIdentifier("vapor.panel.layout.allow")
            Button("Cancel", action: cancel)
                .accessibilityIdentifier("vapor.panel.layout.stop")
        }
    }
}
