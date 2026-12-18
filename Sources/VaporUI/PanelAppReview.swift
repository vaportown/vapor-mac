// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

/// A suggestion has no authority over the person's app library. Review
/// captures only a revision. Creation and pinning are two separate writes.
// spec[impl app.panel.custom]
@MainActor @Observable
final class PanelAppReview {
    enum Phase: Equatable {
        case suggested, loading, ready(PanelAppProposal, ConversationPanel, UInt64), creating, pinning, failed, saved, complete
    }

    private(set) var phase: Phase = .suggested
    private var visit = UUID()

    func cancel() {
        visit = UUID()
        phase = .suggested
    }

    func review(_ proposal: PanelAppProposal, panel: ConversationPanel, client: any NativeAppsServing,
                current: () -> Bool) async {
        guard phase == .suggested || phase == .failed || phase == .saved,
              panel.contains(proposal), current(), !Task.isCancelled else { return }
        let token = visit
        phase = .loading
        do {
            let revision = try await client.perform(.list, revision: nil).revision
            guard visit == token, current(), !Task.isCancelled else { return }
            phase = .ready(proposal, panel, revision)
        } catch {
            if visit == token { phase = .failed }
        }
    }

    func accept(client: any NativeAppsServing, current: () -> Bool, read: () async throws -> ConversationPanel,
                write: (ConversationPanel) async throws -> ConversationPanel) async -> ConversationPanel? {
        guard case .ready(let proposal, let panel, let revision) = phase, current(), !Task.isCancelled else { return nil }
        let token = visit
        phase = .creating
        do {
            // A tab may have been replaced since the panel's last refresh.
            let latest = try await read()
            guard latest == panel, current(), visit == token, !Task.isCancelled else { throw CancellationError() }
            let reply = try await client.perform(.createFromTab(proposal), revision: revision)
            guard visit == token, current(), !Task.isCancelled,
                  let edit = panel.installing(proposal, from: reply) else { throw CancellationError() }
            let latestLibrary = try await client.perform(.list, revision: nil)
            guard visit == token, current(), !Task.isCancelled,
                  proposal.stillInstalled(reply, in: latestLibrary) else { throw CancellationError() }
            phase = .pinning
            let result = try await write(edit)
            guard visit == token, current(), !Task.isCancelled, result.confirms(edit) else { throw CancellationError() }
            phase = .complete
            return result
        } catch {
            if visit == token { phase = phase == .pinning ? .saved : .failed }
            return nil
        }
    }
}

#if os(macOS)
package typealias AppDesignSharing = @MainActor (PanelAppProposal, ConversationPanel, ConversationPanelSource,
                                                 @escaping @MainActor () -> Bool) -> AnyView

package extension EnvironmentValues {
    @Entry var appDesignSharing: AppDesignSharing?
}

struct ProposedPanelApp: View {
    @Environment(\.appDesignSharing) private var sharing
    let proposal: PanelAppProposal
    let panel: ConversationPanel
    let pinned: Bool
    let source: ConversationPanelSource
    let client: any NativeAppsServing
    let current: @MainActor () -> Bool
    let apply: @MainActor (ConversationPanel) -> Void
    @State private var model = PanelAppReview()
    @State private var action: Task<Void, Never>?

    private var fields: String {
        (["Title"] + proposal.fields.map { $0 == .author ? "Author (you)" : $0.label }).joined(separator: ", ")
    }

    private func cancel() {
        action?.cancel()
        action = nil
        model.cancel()
    }

    private func review() {
        action = Task { await model.review(proposal, panel: panel, client: client, current: current) }
    }

    private func create() {
        action = Task {
            let result = await model.accept(client: client, current: current) {
                try await source.request(proposal.subject, nil)
            } write: { change in
                try await source.request(proposal.subject, change)
            }
            if let result, current() { apply(result) }
        }
    }

    var body: some View {
        VaporSmoothScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text("Suggested app").foregroundStyle(VaporTheme.inkMuted)
                Text(verbatim: proposal.title).font(VaporFont.bold(15)).accessibilityAddTraits(.isHeader)
                Text(verbatim: proposal.layout.label + " · " + fields)
                switch model.phase {
                case .suggested:
                    Text("Create a private app on this Mac from your agent’s suggestion.")
                    reviewButton
                    if proposal.subject.kind == .session, let sharing {
                        sharing(proposal, panel, source, current)
                    }
                case .loading:
                    Text("Checking Apps…")
                    cancelButton
                case .ready:
                    Text("Items stay on this Mac. The agent can see a tab named Custom app and its ID. It can’t read your items.")
                    if !pinned { Text("The tab will stay unpinned.") }
                    VaporActionRow {
                        Button(pinned ? "Create and pin" : "Create app", action: create)
                            .buttonStyle(VaporActionButtonStyle(variant: .accent, compact: true))
                            .accessibilityIdentifier("vapor.panel.app.create")
                        cancelButton
                    }
                case .creating:
                    Text("Checking this tab and creating the app…")
                case .pinning, .complete:
                    Text("Updating the tab…")
                case .failed, .saved:
                    Text(model.phase == .saved
                         ? "Saved in Apps. The tab couldn’t be confirmed. Review again to use the same copy."
                         : "Couldn’t confirm this app. Check the tab and review again. Retrying won’t make a second copy.")
                    reviewButton
                }
            }
            .font(VaporFont.reading(13))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
        .privacySensitive()
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in cancel() }
        .onDisappear { cancel() }
    }

    private var reviewButton: some View {
        Button("Review app", action: review)
            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
            .accessibilityIdentifier("vapor.panel.app.review")
    }

    private var cancelButton: some View {
        Button("Cancel", action: cancel)
            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
            .accessibilityIdentifier("vapor.panel.app.cancel")
    }
}
#endif
