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
    @ObservationIgnored private var fetching = false
    @ObservationIgnored private var last: ContinuousClock.Instant?
    @ObservationIgnored private var readers = 0

    func questions(_ task: TaskRecord, access: NotificationFormAccess) -> [Item] {
        guard SessionIdentity.same(task.hostId, access.host), identity == access.identity(for: ""),
              task.state.isActive else { return [] }
        return self[row: Data(task.id.utf8)]
    }

    func watch(_ access: NotificationFormAccess) async {
        guard let list = access.list else { return }
        readers += 1
        defer {
            readers -= 1
            if readers == 0 { publish([:]); identity = nil; last = nil }
        }
        let key = access.identity(for: "")
        while !Task.isCancelled {
            if !fetching, identity != key || (last.map({ $0.duration(to: .now) >= .seconds(5) }) ?? true) {
                fetching = true
                defer { fetching = false }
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
                } catch { index = [:] }
                guard !Task.isCancelled else { return }
                if identity != key { identity = key }
                publish(index)
                last = .now
            }
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
        }
    }
}

extension View {
    @MainActor
    func sessionRequestUpdates(_ store: PoolStore, visible: Bool) -> some View {
        let access = visible && store.confirmedApprovalHost != nil ? store.notificationForms : nil
        return task(id: access?.identity(for: String(store.sessionApprovalRevision))) {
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
