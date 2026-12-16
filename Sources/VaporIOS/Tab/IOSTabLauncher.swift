// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

/// Sessions offer a shortcut only to their own shared request. Pairing
/// and the Mac's offer control access even when a request is current.
@available(iOS 26, *)
struct IOSTabLauncher: View {
    let store: IOSPoolStore
    let host: HostSummary
    var task: TaskRecord?
    @State private var presentation: Presentation?
    @State private var linked = false
    @State private var failed = false

    private struct Presentation: Identifiable {
        let id: UUID
        let session: IOSTabSession
    }

    private var keychain: IOSTabKeychain? {
        guard !store.isPreview, let token = store.cloudToken, !token.isEmpty else { return nil }
        return IOSTabKeychain(deviceAuthorization: token, hostID: host.hostId)
    }

    @MainActor private struct Source {
        let store: IOSPoolStore
        let host: HostSummary
        let task: TaskRecord?
        let visit: UUID

        var current: Bool {
            guard store.accountVisit == visit, !store.isPreview, store.isSignedIn,
                  !store.state.subscriptionRequired, !store.updateRequired,
                  let mac = store.macChoices.host(host.hostId), SessionIdentity.same(mac.name, host.name)
            else { return false }
            guard let task else { return store.selectedTab == .hosts }
            guard store.selectedTab == .tasks, store.sessionActivity.isCurrent(task),
                  let row = store.sessionSelection.inspected(in: store.state.filteredTasks),
                  row.hasSameArchiveBinding(as: task),
                  let expected = task.browserNeed, expected.shared,
                  let live = row.browserNeed, live.shared, live.requestId == expected.requestId
            else { return false }
            return SessionIdentity.same(host.hostId, row.hostId)
        }

        var online: Bool { current && store.macChoices.permits(host.hostId) }
    }

    private var source: Source { Source(store: store, host: host, task: task, visit: store.accountVisit) }

    var body: some View {
        VStack(spacing: 0) {
            if task == nil || linked {
                IOSActionRow(title: task == nil ? "Vapor Browser" : "Open shared tab on " + host.name, chevron: true) {
                    present()
                }
                .accessibilityIdentifier("ios.browser." + host.identityKey)
                .accessibilityLabel("Vapor Browser on " + host.name)
                .accessibilityHint(task == nil ? "Manage pairing or open the tab shared on this Mac." : "Open the tab shared for this session.")
                .disabled(!source.current)
            }
            if failed { Text(IOSTabError.interrupted.recovery).font(IOSType.caption).foregroundStyle(VaporTheme.err) }
        }
        .task(id: store.accountVisit) { refresh() }
        .fullScreenCover(item: $presentation, onDismiss: refresh) { item in
            if source.current, store.accountVisit == item.id {
                IOSTabSheet(session: item.session, hostName: host.name, online: source.online)
            } else {
                Color.clear.onAppear {
                    item.session.cancel()
                    presentation = nil
                }
            }
        }
    }

    private func refresh() {
        if task != nil { linked = (try? keychain?.load()) != nil }
    }

    private func present() {
        let source = self.source
        guard source.current, let chain = keychain, presentation == nil else { return }
        do {
            let request = try store.client.buildRequest(method: "POST", path: "/v2/browser-view")
            let relay = try IOSTabRelay(request: request, hostID: host.hostId)
            let actions = IOSTabActions(
                hostID: host.hostId,
                allowed: { source.online },
                load: chain.load,
                save: chain.save,
                forget: {
                    guard source.current else { throw IOSTabError.access }
                    try chain.forget()
                },
                generate: IOSTabKey.generate,
                sign: { try await $0.sign($1, pairing: $2) },
                exchange: { try await relay.exchange($0) },
                expectedRequest: source.task?.browserNeed?.requestId
            )
            presentation = Presentation(id: source.visit, session: IOSTabSession(actions))
            failed = false
        } catch {
            failed = true
        }
    }
}
