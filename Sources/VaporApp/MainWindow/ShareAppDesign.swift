// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporTabLink
import VaporUI

/// A person can offer this exact design to one phone without opening the Mac
/// library or sharing this session's other tabs, summaries or originals.
// spec[impl app.panel.custom] spec[impl session.content.relay-opt-in]
struct ShareAppDesign: View {
    let store: PoolStore
    let model: MainWindowModel
    let task: TaskRecord
    let proposal: PanelAppProposal
    let panel: ConversationPanel
    let source: ConversationPanelSource
    let current: @MainActor () -> Bool

    @State private var reviewing = false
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
              FieldSubject(row, mode: store.client.mode, hosts: store.accountPresentation.hosts) == proposal.subject
        else { return nil }
        return scope
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let image {
                Text("In this session on your iPhone, tap New tab, then Scan app design. Tap this code within two minutes.")
                Image(decorative: image, scale: 1)
                    .interpolation(.none).resizable().scaledToFit().frame(maxWidth: 180)
                    .padding(16).background(.white).accessibilityLabel("One-time app design code")
            } else if host != nil {
                Text("Sharing the design with one iPhone. Stop to withdraw it before the phone saves a copy.")
            } else if visit != nil {
                Text("Checking the suggested app…")
            } else if reviewing {
                Text("Share the name, layout and fields for two minutes with one iPhone using the same Vapor login and Wi-Fi. This stops other nearby session sharing. The phone can save the design. Your items stay here.")
                Button("Show design code", action: allow)
                    .accessibilityIdentifier("vapor.panel.design.allow")
            } else if selected != nil {
                if failed { Text("Sharing ended. Check the session and try a new code.") }
                Button("Share design with iPhone…") { reviewing = true }
                    .accessibilityIdentifier("vapor.panel.design.share")
            }
            if reviewing {
                Button(visit == nil ? "Cancel" : "Stop sharing") { stop() }
                    .accessibilityIdentifier("vapor.panel.design.stop")
            }
        }
        .font(VaporFont.reading(12))
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
        .fixedSize(horizontal: false, vertical: true)
        .privacySensitive()
        .task(id: visit) { [visit] in
            if let visit, !Task.isCancelled { await start(visit) }
        }
        .onChange(of: selected) { _, _ in if reviewing { stop() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in stop() }
        .onDisappear { stop() }
    }

    private func allow() {
        guard reviewing, visit == nil, let scope = selected,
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
        reviewing = false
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
            let binding = try await NearbyAppDesign.binding(scope, subject: proposal.subject,
                                                           owner: store.client.fetchCurrentDeviceUserId(token: token))
            let read: NearbyHistoryHost.Read = { index in
                guard index == nil else { throw CancellationError() }
                return try await NearbyAppDesign.page(proposal, panel: panel) {
                    visit == id && selected == scope && store.chapterAccess === grant && model.chapterAccess === grant
                } fresh: {
                    try CloudHostLinker.requirePerson()
                    return try await source.read(proposal.subject)
                }
            }
            _ = try await read(nil)
            let sharing = try NearbyHistoryHost(appDesignBinding: binding, onClose: {
                if visit == id { stop(failed: true) }
            }, read: read)
            guard let code = sharing.code, let picture = ShareChapterHistory.render(code) else {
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
