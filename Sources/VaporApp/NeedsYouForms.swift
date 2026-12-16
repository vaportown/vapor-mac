// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

extension PoolStore {
    /// Inspecting the menu in a preview or through another connection cannot start
    /// the installed local-person client. The CLI rechecks the selected host and
    /// capability when each read or explicitly confirmed answer runs.
    private var notificationHost: String? {
        guard allowConnections, usesManagedHostEndpoint, !state.subscriptionRequired,
              let features = daemonFeatures, features.features.contains("local-notification-answer-v1"),
              let host = features.host, state.hosts.count == 1, state.uniqueHost(host)?.online == true,
              state.selectedHostId.map({ SessionIdentity.same(host, $0) }) ?? true else { return nil }
        return host
    }

    var notificationForms: NotificationFormAccess? {
        guard let host = notificationHost else { return nil }
        let generation = connectionGeneration
        return Self.localNotificationForms(host: host, isCurrent: { [weak self] in
            guard let self, self.connectionGeneration == generation else { return false }
            return SessionIdentity.same(self.notificationHost, host)
        })
    }

    static func localNotificationForms(
        host: String,
        isCurrent: @escaping @MainActor @Sendable () -> Bool = { true },
        receiptKey: @escaping @Sendable (Data) -> String = { NotificationFormAccess.deviceReceiptKey(defaults: .standard)($0) },
        run: @escaping @Sendable ([String], Data) async throws -> Data = { arguments, body in
            try await CloudHostLinker.runInstalledCLI(arguments: arguments, input: body, endpoint: .defaultLocal)
        }
    ) -> NotificationFormAccess {
        struct Host: Encodable { let host_id: String; var before: String? }
        let binding = Host(host_id: host)
        @Sendable func read<T: Decodable & Sendable>(_ args: [String], _ body: Data, as type: T.Type) async throws -> T {
            guard await isCurrent(), !Task.isCancelled else { throw CancellationError() }
            let bytes = try await run(["notification", "form"] + args + ["--stdin"], body)
            guard await isCurrent(), !Task.isCancelled else { throw CancellationError() }
            guard bytes.count <= 96 * 1024 else { throw CocoaError(.fileReadCorruptFile) }
            return try JSONDecoder().decode(type, from: bytes)
        }
        return NotificationFormAccess(host: host, mountID: host, surface: "mac", receiptKey: receiptKey, list: { before in
            guard before.map(NotificationFormRecord.validID) ?? true else { throw CocoaError(.fileReadCorruptFile) }
            return try await read(["list"], JSONEncoder().encode(Host(host_id: host, before: before)), as: NotificationFormList.self)
        }, show: { id in
            guard NotificationFormRecord.validID(id) else { throw CocoaError(.fileReadCorruptFile) }
            return try await read(["show", id], JSONEncoder().encode(binding), as: NotificationFormRecord.self)
        }, answer: { id, submission in
            guard NotificationFormRecord.validID(id), host.utf8.elementsEqual(submission.host_id.utf8) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return try await read(["answer", id], JSONEncoder().encode(submission), as: NotificationFormRecord.self)
        })
    }
}

/// Person opens this sheet from the normal menubar. No notification or answer is
/// issued by mounting the sheet or consulting its host-backed list.
@MainActor
struct NeedsYouForms: View {
    let access: NotificationFormAccess
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var listed: NotificationFormList?
    @State private var unavailable = false
    @State private var selected: String?
    @State private var before: String?
    @State private var refresh = UUID()
    @State private var scroll = VaporScrollController()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if selected == nil {
                    Text("Needs you").font(VaporFont.bold(18))
                } else {
                    Button("All requests") { selected = nil; clear() }
                }
                Spacer()
                Button("Done") { dismiss() }
            }.vaporPageMargin(.compact)
            if let selected {
                NotificationFormView(access: access, notificationID: selected)
            } else if let listed {
                if listed.items.isEmpty { Text("No open requests on this page.").font(VaporFont.reading(12)).vaporPageMargin(.compact) }
                VaporSmoothScrollView(controller: scroll) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(listed.items) { item in
                            Button {
                                guard !unavailable, self.listed?.items.contains(item) == true else { return }
                                selected = item.id
                                clear()
                            } label: {
                                VStack(alignment: .leading) {
                                    VaporMarkdownPreview(item.title, size: 13, role: .title)
                                    if let mission = item.mission_id { Text("Mission " + mission).font(VaporFont.regular(11)) }
                                    else if let session = item.session_id { Text(session).font(VaporFont.regular(11)) }
                                }
                                .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .markdownRowActions()
                            .disabled(unavailable)
                            .accessibilityIdentifier("notification-row-" + item.id)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).vaporPageMargin(.compact)
                }
            } else if !unavailable {
                Text("Checking the host…").vaporPageMargin(.compact)
            }
            if selected == nil, unavailable {
                HStack {
                    Text(listed == nil ? "Requests unavailable." : "Couldn’t update requests.").font(VaporFont.reading(12))
                    Button("Retry") { refresh = UUID() }
                        .accessibilityIdentifier("notification-forms-retry")
                }.vaporPageMargin(.compact)
            }
            if selected == nil, before != nil || listed?.next_before != nil {
                HStack {
                    if before != nil { Button("Newest requests") { before = nil; clear() } }
                    if !unavailable, let next = listed?.next_before, NotificationFormRecord.validID(next) {
                        Button("Older requests") { before = next; clear() }
                            .accessibilityIdentifier("notification-forms-older")
                    }
                }.vaporPageMargin(.compact)
            }
        }.padding(.vertical, VaporPageMargin.compact.rawValue).frame(minWidth: 280, idealWidth: 440, minHeight: 220, idealHeight: 430)
        .background(VaporTheme.panelBg).foregroundStyle(VaporTheme.ink)
        .font(VaporFont.regular(13))
        .buttonStyle(VaporActionButtonStyle())
        .task(id: refresh) {
            guard scene != .background, selected == nil, let list = access.list else { return }
            let key = refresh
            while !Task.isCancelled {
                do {
                    let current = try await list(before)
                    guard key == refresh, !Task.isCancelled else { return }
                    listed = current
                    unavailable = false
                } catch {
                    guard key == refresh, !Task.isCancelled else { return }
                    if !VaporClientError.canRetryDraftRead(error) { listed = nil }
                    unavailable = true
                }
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
        .onChange(of: scene) { _, phase in if phase == .active || phase == .background { refresh = UUID() } }
        .onDisappear { clear() }
    }

    private func clear() { listed = nil; unavailable = false; refresh = UUID() }
}

@MainActor
struct NeedsYouFormsButton: View {
    let access: NotificationFormAccess
    @State private var visible = false
    var body: some View {
        Button("Requests") { visible = true }
            .buttonStyle(VaporActionButtonStyle(compact: true))
            .help("Review requests from this Mac")
            .accessibilityIdentifier("notification-forms-open")
            .sheet(isPresented: $visible) { NeedsYouForms(access: access).id(access.identity(for: "")) }
    }
}
