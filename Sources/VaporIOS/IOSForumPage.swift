import SwiftUI
import VaporMacCore
import VaporUI

struct IOSForumPage: View {
    let store: IOSPoolStore
    @State private var snapshot = ForumSnapshot()
    @State private var hostSnapshot: ForumSnapshot?
    @State private var selection: String?
    @State private var filter = ""
    @State private var failure: String?
    @State private var cachedAt: Date?
    @State private var suspended = false
    @State private var pending: UInt64 = 0
    @State private var showingNewThread = false
    @State private var title = ""
    @State private var bodyText = ""
    @State private var creating = false
    private struct SavedForum: Codable, Sendable { let snapshot: ForumSnapshot; let confirmedAt: Date }
    private func cacheName(_ host: String?) -> String { host.map { "forum:host:" + $0 } ?? "forum:all" }
    private var scope: ForumConnection { .init(mode: store.client.mode, hostId: store.state.selectedHostId) }
    private func current(_ target: ForumConnection) -> Bool {
        !Task.isCancelled && !suspended && !store.isPreview && !store.state.subscriptionRequired && target == scope
    }

    var body: some View {
        VStack(spacing: 0) {
            if let cachedAt {
                Text("Last saved " + cachedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
            }
            if pending > 0 {
                Text("Changes saved on this device. Waiting to sync.")
                    .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
            }
            if let failure {
                Text(failure).font(VaporFont.regular(12)).foregroundStyle(VaporTheme.warn)
                Button("Retry") { Task { await refresh(scope) } }.buttonStyle(VaporActionButtonStyle(variant: .secondary))
            }
            if scope.hostId == nil, cachedAt != nil, !store.state.subscriptionRequired {
                if showingNewThread {
                    VStack(alignment: .leading, spacing: 6) {
                        TextField("Thread title", text: $title)
                        TextField("Opening post", text: $bodyText, axis: .vertical)
                        HStack {
                            Button("Post") { Task { await createThread() } }
                                .disabled(creating || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            Button("Cancel") { showingNewThread = false }.disabled(creating)
                        }.buttonStyle(VaporActionButtonStyle(variant: .secondary))
                    }.font(VaporFont.regular(13)).padding(10)
                } else {
                    Button("New thread") { showingNewThread = true }.buttonStyle(VaporActionButtonStyle(variant: .secondary))
                }
            }
            VaporForumWorkspaceView(snapshot: snapshot, selectedThreadId: $selection, filter: $filter,
                client: store.isPreview ? nil : store.client, hostId: scope.hostId,
                handoff: Binding(get: { store.workspacePageHandoff }, set: { store.workspacePageHandoff = $0 }),
                onAnswerQuestion: { question, answer, keep in
                    await submit(hasRecord: { $0.questions.contains { $0.id == question.id } },
                        local: { try await $0.answer(question: question.id, text: answer, keep: keep) },
                        online: { client, host in
                            _ = try await client.answerForumQuestion(questionId: question.id,
                                payload: ForumAnswerRequest(answer: answer, keepDecision: keep), hostId: host)
                        })
                }, onPostReply: { thread, text in
                    await submit(hasRecord: { $0.threads.contains { $0.id == thread.id } },
                        local: { _ = try await $0.post(project: thread.project, thread: thread.id, body: text) },
                        online: { client, host in
                            _ = try await client.createForumPost(ForumPostRequest(threadId: thread.id, bodyMd: text), hostId: host)
                        })
                })
                .environment(\.vaporBlobSource, store.isPreview ? nil : VaporBlobSource(client: store.client, hostId: scope.hostId))
                .id(scope)
        }
        .task(id: scope) {
            suspended = false
            clear()
            #if DEBUG
            if store.isPreview {
                if let scenario = IOSPreviewScenario.current, [.offlineForumEdit, .offlineForumReopened].contains(scenario) {
                    await replayOfflineForum(scenario)
                }
                return
            }
            #endif
            let target = scope
            if let cache = store.confirmedCache, let saved = await cache.load(SavedForum.self, name: cacheName(target.hostId)), current(target) {
                snapshot = saved.snapshot
                hostSnapshot = saved.snapshot
                cachedAt = saved.confirmedAt
            }
            await refresh(target)
        }
        .onReceive(NotificationCenter.default.publisher(for: .vaporPairedWorkspaceSuspended).receive(on: RunLoop.main)) { note in
            guard fromCurrentReplica(note) else { return }
            suspended = true
            store.confirmedCache?.clear()
            clear()
        }
        .onReceive(NotificationCenter.default.publisher(for: .vaporPairedWorkspaceChanged).receive(on: RunLoop.main)) { note in
            guard fromCurrentReplica(note) else { return }
            let target = scope
            guard let sender = note.object as? PairedOfflineWorkspace else { return }
            Task {
                guard let status = try? await sender.status(), status.confirmedAt != nil, scope == target else { return }
                suspended = false
                _ = await readReplica(target)
            }
        }
        .onChange(of: store.state.subscriptionRequired) { _, required in
            if required { clear() } else { Task { await refresh(scope) } }
        }
    }

    #if DEBUG
    private func replayOfflineForum(_ scenario: IOSPreviewScenario) async {
        let title = "Release checklist"
        let text = "The signed build is ready for the next device."
        do {
            let fixture = try PairedOfflineWorkspace.openJourneyFixture()
            if scenario == .offlineForumEdit {
                let initial = try await fixture.forum()
                guard initial.posts.isEmpty else { throw VaporClientError.invalidResponse }
                _ = try await fixture.post(project: "vapor", thread: nil, title: title, body: text)
            }
            let status = try await fixture.status()
            snapshot = try await fixture.forum()
            cachedAt = status.confirmedAt
            pending = status.pending
            if scenario == .offlineForumReopened { selection = snapshot.threads.first?.id }
            let valid = snapshot.posts.count == 1 && snapshot.threads.count == 1 && pending == 2
                && snapshot.posts.first?.bodyMd == text && snapshot.threads.first?.title == title && cachedAt != nil
            try await Task.sleep(for: .milliseconds(200))
            IOSPreview.writeCheckpoint(store, forumReady: valid)
        } catch { IOSPreview.writeCheckpoint(store, forumReady: false) }
    }
    #endif

    private func fromCurrentReplica(_ notification: Notification) -> Bool {
        guard let sender = notification.object as? PairedOfflineWorkspace,
              let current = try? PairedOfflineWorkspace.open(for: scope.mode) else { return false }
        return sender === current
    }

    private func clear() {
        snapshot = ForumSnapshot()
        hostSnapshot = nil
        selection = nil
        filter = ""
        failure = nil
        cachedAt = nil
        pending = 0
        title = ""
        bodyText = ""
        showingNewThread = false
        creating = false
    }

    @discardableResult
    private func readReplica(_ target: ForumConnection) async -> Bool {
        guard current(target), let replica = try? PairedOfflineWorkspace.open(for: target.mode),
              let status = try? await replica.status(), let confirmed = status.confirmedAt,
              let local = try? await replica.forum(), current(target) else { return false }
        pending = status.pending
        if target.hostId == nil {
            snapshot = local
            cachedAt = confirmed
        } else if let hostSnapshot {
            snapshot = hostSnapshot.mergingPairedForum(local)
        }
        return true
    }

    private func refresh(_ target: ForumConnection) async {
        guard current(target) else { return }
        if await readReplica(target), target.hostId == nil {
            failure = nil
            return
        }
        let client = store.client
        do {
            let loaded = try await client.fetchForumSnapshot(hostId: target.hostId)
            guard current(target) else { return }
            snapshot = loaded
            hostSnapshot = loaded
            cachedAt = nil
            store.confirmedCache?.save(SavedForum(snapshot: loaded, confirmedAt: Date()), name: cacheName(target.hostId))
            _ = await readReplica(target)
            if current(target) { failure = nil }
        } catch {
            guard current(target) else { return }
            if store.handleReadAccessError(error) { clear() }
            failure = error.companionDescription
        }
    }

    private func submit(hasRecord: (ForumSnapshot) -> Bool, local: (PairedOfflineWorkspace) async throws -> Void,
                        online: (VaporClient, String?) async throws -> Void) async -> Bool {
        let target = scope
        guard current(target) else { return false }
        let client = store.client
        do {
            if let replica = try? PairedOfflineWorkspace.open(for: target.mode),
               let data = try? await replica.forum(), current(target), hasRecord(data) {
                try await local(replica)
                _ = await readReplica(target)
            } else {
                guard current(target), cachedAt == nil else {
                    throw CocoaError(.fileReadNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "Reconnect to this host to load this discussion before posting."])
                }
                try await online(client, target.hostId)
                if current(target) { await refresh(target) }
            }
            return current(target)
        } catch {
            if current(target) { failure = error.companionDescription }
            return false
        }
    }

    private func createThread() async {
        let target = scope
        guard current(target), target.hostId == nil, !creating else { return }
        creating = true
        defer { if current(target) { creating = false } }
        do {
            let replica = try PairedOfflineWorkspace.open(for: target.mode)
            _ = try await replica.post(project: "", thread: nil, title: title, body: bodyText)
            guard current(target) else { return }
            showingNewThread = false
            title = ""
            bodyText = ""
            failure = nil
            await readReplica(target)
        } catch { if current(target) { failure = error.companionDescription } }
    }
}
