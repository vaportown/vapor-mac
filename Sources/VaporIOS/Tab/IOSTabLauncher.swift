// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

extension IOSPoolStore {
    func browserPin(for task: TaskRecord) -> PhoneBrowserPin? {
        guard task.browserNeed?.shared == true, selectedTab == .tasks, sessionActivity.isCurrent(task),
              let current = sessionSelection.inspected(in: state.filteredTasks) else { return nil }
        if !isPreview {
            guard #available(iOS 26, *), isSignedIn, !state.subscriptionRequired, !updateRequired,
                  macChoices.permits(task.hostId) else { return nil }
        }
        return PhoneBrowserPin(task, current: current, visit: accountVisit)
    }
}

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
        var id: UUID { source.visit }
        let source: Source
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
            return SessionIdentity.same(host.hostId, task.hostId) && store.browserPin(for: task) != nil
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
            if source.current, item.source.current {
                IOSTabSheet(session: item.session, hostName: host.name, online: item.source.online)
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
            presentation = Presentation(source: source, session: IOSTabSession(actions))
            failed = false
        } catch {
            failed = true
        }
    }
}
