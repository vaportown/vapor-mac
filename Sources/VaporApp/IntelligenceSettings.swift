// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

struct IntelligenceSettings: View {
    let store: PoolStore
    let overlayCoordinator: VaporOverlayCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Session summaries")
                .font(VaporFont.bold(15)).foregroundStyle(VaporTheme.ink)
            AutomaticSummarySettings(store: store)
            VaporHairline()
            ComposerModelSetting(store: store, overlayCoordinator: overlayCoordinator)
            VaporHairline()
            Text("Routing")
                .font(VaporFont.bold(15)).foregroundStyle(VaporTheme.ink)
            RoutingSettings(store: store, menus: overlayCoordinator)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("vapor.settings.intelligence")
    }
}

// spec[impl writing.send.draft-only]
struct ComposerModelSetting: View {
    let store: PoolStore
    let overlayCoordinator: VaporOverlayCoordinator
    @State private var trigger = VaporViewHandle()

    private func choose() {
        guard let frame = trigger.bounds(in: overlayCoordinator.hostHandle) else { return }
        store.openModelPicker(in: overlayCoordinator, settingsFrame: frame)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("New prompts").font(VaporFont.bold(15)).foregroundStyle(VaporTheme.ink)
            Text("Choose a model or tier and set Ultra for the composer on this Mac. Running sessions and summaries keep their settings.")
            if let provider = store.selectedProvider {
                Text("Choosing a model replaces the \(provider.displayName) selection for this draft.")
            }
            Button("Model · \(store.modelPreference.label)", action: choose)
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                .vaporMenuKeys(overlayCoordinator) { choose() }
                .vaporMenuAnchor(trigger)
                .accessibilityIdentifier("vapor.settings.prompt-model")
        }
        .font(VaporFont.reading(12)).foregroundStyle(VaporTheme.inkMuted)
    }
}

// spec[impl summary.turn.automatic] spec[impl helper.vendor-setting]
/// A returning person can dismiss the suggestion without changing the host.
/// Unknown, disconnected, and previously decided policies never qualify.
struct SummaryInvitation: View {
    typealias Connection = AutomaticSummarySettings.Connection
    let store: PoolStore
    let review: () -> Void

    var body: some View {
        if !store.isOnboardingOpen, let connection = Connection.current(store),
           store.daemonFeatures?.features.contains(DaemonCapabilitySet.automaticSummaries) == true {
            Invitation(connection: connection, store: store, review: review)
                .id(connection)
        }
    }

    /// This local preference can only hide the invitation. Summary consent
    /// always comes from the connected host and requires an explicit save.
    struct Dismissal {
        private static let hostKey = "vapor.summaries.dismissedHost"
        let defaults: UserDefaults

        func matches(_ host: [UInt8]) -> Bool {
            !host.isEmpty && defaults.data(forKey: Self.hostKey) == Data(host)
        }

        func save(_ host: [UInt8]) {
            guard (1...256).contains(host.count) else { return }
            defaults.set(Data(host), forKey: Self.hostKey)
        }
    }

    private struct Invitation: View {
        let connection: Connection
        let store: PoolStore
        let review: () -> Void
        @State private var visible = false

        private var dismissal: Dismissal { Dismissal(defaults: store.identityDefaults) }

        var body: some View {
            VStack(spacing: 0) {
                if visible {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Get a summary after each turn")
                            .font(VaporFont.regular(13)).foregroundStyle(VaporTheme.ink)
                        Text("Review the model, what it receives, and your fuel limits.")
                            .font(VaporFont.reading(12)).foregroundStyle(VaporTheme.inkMuted)
                        HStack {
                            Button("Review summaries") {
                                dismiss()
                                review()
                            }
                            .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                            .accessibilityIdentifier("vapor.summaries.review")
                            Button("Dismiss") { dismiss() }
                                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                                .accessibilityIdentifier("vapor.summaries.dismiss")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.bottom, 8)
                }
            }
            .task { await check() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                if visible { Task { await check() } }
            }
        }

        private func check() async {
            guard !dismissal.matches(connection.host) else { return }
            let settings = AutomaticSummaries(expectedHost: connection.name,
                requiresCatalog: store.daemonFeatures?.features.contains(DaemonCapabilitySet.summarySelection) == true)
            await settings.read { try await connection.run($0, on: store) }
            if !Task.isCancelled, connection == Connection.current(store), !dismissal.matches(connection.host) {
                visible = settings.policy?.undecided == true
            }
        }

        private func dismiss() {
            dismissal.save(connection.host)
            visible = false
        }
    }
}
