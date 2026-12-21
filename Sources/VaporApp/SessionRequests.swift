// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

/// One read for both open surfaces, independent of how many rows are visible.
@MainActor @Observable
final class SessionRequestList {
    typealias Item = NotificationFormList.Item
    @ObservationIgnored private var items: [Data: [Item]] = [:]

    // Observe each session separately, including the first question it receives.
    subscript(row id: Data) -> [Item] {
        access(keyPath: \.[row: id])
        return items[id] ?? []
    }

    func publish(_ index: [Data: [Item]]) {
        for id in Set(items.keys).union(index.keys) where items[id] != index[id] {
            withMutation(keyPath: \.[row: id]) { items[id] = index[id] }
        }
    }

    private var identity: [Data]?
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var readers: [UUID: AsyncStream<Void>.Continuation] = [:]

    func questions(_ task: TaskRecord, access: NotificationFormAccess) -> [Item] {
        guard SessionIdentity.same(task.hostId, access.host), identity == access.readerIdentity(for: ""),
              task.state.isActive else { return [] }
        return self[row: Data(task.id.utf8)]
    }

    func watch(_ access: NotificationFormAccess) async {
        guard let list = access.list, !Task.isCancelled else { return }
        let key = access.readerIdentity(for: "")
        if identity != key {
            stop()
            identity = key
        }
        let id = UUID()
        let (lifetime, end) = AsyncStream<Void>.makeStream()
        readers[id] = end
        if worker == nil {
            // The list belongs to all foreground views. Closing the first one
            // must not cancel the initial read or drop a change during it.
            worker = Task {
                await access.follow { await self.refresh(list) }
                if !Task.isCancelled { self.stop() }
            }
        }
        // An identity change finishes all readers. A disappearing view
        // cancels just its own stream, even while the worker is reading.
        for await _ in lifetime {}
        if readers.removeValue(forKey: id) != nil && readers.isEmpty { stop() }
    }

    private func refresh(_ list: @Sendable (String?) async throws -> NotificationFormList) async -> Bool {
        var index: [Data: [Item]] = [:]
        var cursor: String?
        var seen = Set<String>()
        do {
            repeat {
                try Task.checkCancellation()
                let page = try await list(cursor)
                for row in page.items {
                    guard seen.insert(row.id).inserted, NotificationFormRecord.validID(row.id) else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    if let id = row.session_id { index[Data(id.utf8), default: []].append(row) }
                }
                cursor = page.next_before
                if let cursor, cursor != page.items.last?.id { throw CocoaError(.fileReadCorruptFile) }
            } while cursor != nil
            try Task.checkCancellation()
            publish(index)
            return true
        } catch {
            if !Task.isCancelled { publish([:]) }
            return false
        }
    }

    func stop() {
        worker?.cancel()
        worker = nil
        for reader in readers.values { reader.finish() }
        readers.removeAll()
        publish([:])
        identity = nil
    }
}

extension View {
    @MainActor
    func sessionRequestUpdates(_ store: PoolStore, visible: Bool) -> some View {
        modifier(SessionRequestUpdates(store: store, visible: visible))
    }
}

private struct SessionRequestUpdates: ViewModifier {
    let store: PoolStore
    let visible: Bool
    @Environment(\.scenePhase) private var scene

    func body(content: Content) -> some View {
        let access = visible && scene != .background && store.confirmedApprovalHost != nil ? store.notificationForms : nil
        return content.task(id: access?.readerIdentity(for: String(store.sessionApprovalRevision))) {
            if let access { await store.sessionRequests.watch(access) }
        }
    }
}

@MainActor
struct SessionRequests: View {
    let task: TaskRecord
    let store: PoolStore
    @State private var selected: NotificationFormList.Item?

    var body: some View {
        if selected != nil || (task.state.isActive && !store.sessionRequests[row: Data(task.id.utf8)].isEmpty),
           let access = store.notificationForms, store.confirmedApprovalHost != nil {
            let epoch = store.sessionApprovalRevision
            let rows = store.sessionRequests.questions(task, access: access)
            if !rows.isEmpty || selected != nil {
                VStack(alignment: .leading, spacing: 6) {
                    if task.needsYou && !rows.isEmpty {
                        VaporSectionHeader(rows.count == 1 ? "Request in Vapor" : "Requests in Vapor")
                    }
                    ForEach(rows) { row in
                        Button { selected = row } label: {
                            VaporMarkdownPreview(row.title, size: 12, role: .title).lineLimit(2).multilineTextAlignment(.leading)
                        }
                        .buttonStyle(VaporActionButtonStyle(compact: true))
                        .markdownRowActions()
                        .accessibilityLabel("Review request, " + row.title)
                        .accessibilityIdentifier("vapor.session.question." + row.id)
                    }
                }
                .sheet(item: $selected) { item in
                    let live: @MainActor @Sendable () -> Bool = { [weak owner = store, task] in
                        guard let store = owner, store.sessionApprovalRevision == epoch, store.notificationForms != nil,
                              SessionIdentity.same(store.confirmedApprovalHost, task.hostId) else { return false }
                        let rows = store.state.filteredTasks.filter {
                            SessionIdentity.same($0.id, task.id) && SessionIdentity.same($0.hostId, task.hostId)
                        }
                        guard rows.count == 1, let row = rows.first else { return false }
                        return row.state.isActive && row.createdAtSecs == task.createdAtSecs && row.pid == task.pid
                            && SessionIdentity.same(row.sessionId, task.sessionId)
                    }
                    if let scoped = access.sessionRequest(item, taskID: task.id, isCurrent: { await live() }) {
                        VStack(alignment: .trailing, spacing: 8) {
                            Button("Done") { selected = nil }.buttonStyle(VaporActionButtonStyle(compact: true))
                            if let sharing = QuestionSharing.local(store, item: item, access: scoped, live: live) {
                                ShareQuestion(sharing: sharing)
                                    .id([Data(item.id.utf8), Data(item.updated.utf8), Data(String(epoch).utf8)])
                            } else {
                                NotificationFormView(access: scoped, notificationID: item.id)
                            }
                        }
                        .padding(VaporPageMargin.compact.rawValue)
                        .frame(minWidth: 280, idealWidth: 440, minHeight: 220, idealHeight: 430)
                        .background(VaporTheme.panelBg)
                    }
                }
            }
        }
    }
}
