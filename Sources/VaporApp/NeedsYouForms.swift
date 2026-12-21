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
        let state = accountPresentation
        guard allowConnections, usesManagedHostEndpoint, !state.subscriptionRequired,
              let features = daemonFeatures, features.features.contains("local-notification-answer-v1"),
              let host = features.host, state.hosts.count == 1, state.uniqueHost(host)?.online == true,
              state.selectedHostId.map({ SessionIdentity.same(host, $0) }) ?? true else { return nil }
        return host
    }

    var notificationForms: NotificationFormAccess? {
        guard !notificationChanges.closed, let host = notificationHost else { return nil }
        let generation = connectionGeneration
        let supported = daemonFeatures?.features.contains("events") == true
        let observer = notificationChanges
        let visit = observer.visit
        let current: NotificationChanges.Current = { [weak self, weak observer] in
            guard let self, self.connectionGeneration == generation, observer?.visit == visit,
                  self.daemonFeatures?.features.contains("events") == supported else { return false }
            return SessionIdentity.same(self.notificationHost, host)
        }
        let local = Self.localNotificationForms(host: host, isCurrent: current)
        guard supported else { return local }
        return local.observing(visit) { [weak self] id in
            observer.subscribe(id, host: host, current: current) { [weak self] position in
                guard let client = self?.client, current() else { throw CancellationError() }
                return try await client.notificationEvents(after: position)
            }
        }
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
    private struct Listing {
        var items: [NotificationFormList.Item] = []
        var next: String?
        var cursors: Set<String> = []
        var madeProgress = false

        mutating func append(_ page: NotificationFormList) throws {
            if let next { cursors.insert(next) }
            guard page.next_before.map({ NotificationFormRecord.validID($0) && !cursors.contains($0) }) ?? true,
                  page.items.allSatisfy({ NotificationFormRecord.validID($0.id) }) else {
                throw VaporClientError.invalidResponse
            }
            var seen = Set(items.map(\.id))
            let additions = page.items.filter { seen.insert($0.id).inserted }
            madeProgress = !additions.isEmpty
            items += additions
            next = page.next_before
        }
    }
    @State private var listed: Listing?
    @State private var unavailable = false
    @State private var selected: String?
    @State private var extending = false
    @State private var failedCursor: String?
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
                if listed.items.isEmpty {
                    Text(listed.next == nil ? "No open requests." : "No open requests on this page.").font(VaporFont.reading(12)).vaporPageMargin(.compact)
                }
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
                        if let next = listed.next, !unavailable {
                            VaporPageFooter("Older requests", id: listed.madeProgress ? next : nil, loading: extending,
                                            error: failedCursor == next ? "Couldn’t read older requests." : nil) {
                                guard !extending, self.listed?.next == next else { return }
                                extending = true
                                failedCursor = nil
                                refresh = UUID()
                            }
                            .accessibilityIdentifier("notification-forms-older")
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
        }.padding(.vertical, VaporPageMargin.compact.rawValue).frame(minWidth: 280, idealWidth: 440, minHeight: 220, idealHeight: 430)
        .background(VaporTheme.panelBg).foregroundStyle(VaporTheme.ink)
        .font(VaporFont.regular(13))
        .buttonStyle(VaporActionButtonStyle())
        .task(id: refresh) {
            guard scene != .background, selected == nil, let list = access.list else { return }
            let key = refresh
            // One reader owns both refresh and extension. An
            // extension reads only its next cursor. A subsequent refresh
            // rechecks all loaded requests before replacing the list.
            await access.follow {
                let cursor = extending ? listed?.next : nil
                do {
                    let target = listed?.cursors.count ?? 0
                    var result = cursor == nil ? Listing() : listed ?? Listing()
                    repeat {
                        let page = try await list(result.next)
                        guard key == refresh, !Task.isCancelled else { return false }
                        try result.append(page)
                    } while cursor == nil && result.next != nil && result.cursors.count < target
                    listed = result
                    unavailable = false
                    if result.next != failedCursor { failedCursor = nil }
                } catch {
                    guard key == refresh, !Task.isCancelled else { return false }
                    if VaporClientError.canRetryRead(error), let cursor {
                        failedCursor = cursor
                    } else {
                        if !VaporClientError.canRetryRead(error) { listed = nil }
                        unavailable = true
                    }
                }
                extending = false
                return !unavailable && failedCursor == nil
            }
        }
        .onChange(of: scene) { _, phase in
            if phase == .active || phase == .background { extending = false; refresh = UUID() }
        }
        .onDisappear { clear() }
    }

    private func clear() {
        listed = nil
        unavailable = false
        extending = false
        failedCursor = nil
        refresh = UUID()
    }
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
            .sheet(isPresented: $visible) { NeedsYouForms(access: access).id(access.readerIdentity(for: "")) }
    }
}
