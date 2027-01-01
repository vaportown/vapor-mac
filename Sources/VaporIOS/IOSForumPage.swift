// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import SwiftUI
import VaporMacCore
import VaporUI

struct IOSForumPage: View {
    let store: IOSPoolStore
    @State private var snapshot = ForumSnapshot()
    @State private var hostSnapshot: ForumSnapshot?
    @State private var selection: String?
    @State private var selectedQuestion: String?
    @State private var lastReply: (editor: ObjectIdentifier, receipt: ForumReplyReceipt)?
    @State private var readID = UUID()
    @State private var writeID: UUID?
    @State private var filter = ""
    @State private var failure: String?
    @State private var firstRead = ForumReadState.loading
    @State private var cachedAt: Date?
    @State private var suspended = false
    @State private var hostDenied = false
    @State private var pending: UInt64 = 0
    private struct SavedForum: Codable, Sendable { let snapshot: ForumSnapshot; let confirmedAt: Date }
    private func cacheName(_ host: String) -> String { "forum:host:" + host }
    private var scope: ForumConnection { store.forumSelection.scope(mode: store.client.mode) }
    private var showingReplica: Bool { scope.hostId == nil && hostSnapshot == nil && cachedAt != nil }
    private var currentDrafts: ForumDrafts? { showingReplica ? store.forumDrafts.replica : store.forumDrafts.host }
    private var replyReceipt: ForumReplyReceipt? {
        guard let currentDrafts, lastReply?.editor == ObjectIdentifier(currentDrafts) else { return nil }
        return lastReply?.receipt
    }
    private var readerHost: String? { showingReplica ? nil : store.forumSelection.remoteHost }
    private var hasAccess: Bool { !suspended && !store.isPreview && store.isSignedIn && !store.state.subscriptionRequired }
    private var readerClient: VaporClient? {
        guard hasAccess, !hostDenied, showingReplica || readerHost != nil else { return nil }
        return store.client
    }
    private func current(_ target: ForumConnection) -> Bool {
        !Task.isCancelled && hasAccess && target == scope
    }

    // A saved host snapshot and a confirmed account sync can both be empty.
    // spec[impl ui.empty.next-action]
    private var readState: ForumReadState {
        if store.isPreview { return .ready }
        guard hasAccess else { return .restricted }
        if cachedAt != nil || hostSnapshot != nil { return .ready }
        // A list can arrive with several Macs and leave the selected host unchanged.
        if firstRead == .disconnected && !store.state.hosts.isEmpty { return .chooseMac }
        return firstRead
    }

    private var canStartThread: Bool {
        showingReplica && readState == .ready
    }

    private var threadFieldBackground: some View {
        RoundedRectangle(cornerRadius: IOSMetric.controlRadius, style: .continuous).fill(VaporTheme.fieldBg)
            .overlay(RoundedRectangle(cornerRadius: IOSMetric.controlRadius, style: .continuous)
                .strokeBorder(VaporTheme.rule, lineWidth: 0.75))
    }

    // spec[impl ui.navigation.compact-detail]
    var body: some View {
        GeometryReader { pane in
            workspace
                .vaporBackSwipe(width: pane.size.width, perform: showThreads)
                .accessibilityAction(.escape, showThreads)
        }
    }

    private func showThreads() {
        guard !canStartThread || !store.forumDrafts.opening.showing else { return }
        selection = nil
        selectedQuestion = nil
    }

    private var workspace: some View {
        @Bindable var opening = store.forumDrafts.opening
        return VStack(spacing: 0) {
            IOSHeader("Forum") {
                if canStartThread && !opening.showing {
                    IOSIconButton(glyph: .add, label: "New thread", tint: VaporTheme.accent) { opening.showing = true }
                }
            }
            if let cachedAt, readState == .ready {
                Text("Last saved " + cachedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(IOSType.micro).foregroundStyle(VaporTheme.inkMuted)
                    .padding(.horizontal, IOSMetric.gutter).padding(.top, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if pending > 0, readState == .ready {
                Text("Changes saved on this device. Waiting to sync.")
                    .font(VaporFont.reading(11.5)).foregroundStyle(VaporTheme.inkMuted)
                    .padding(.horizontal, IOSMetric.gutter).padding(.top, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let failure, readState == .ready {
                HStack(spacing: 10) {
                    Text(failure).font(IOSType.caption).foregroundStyle(VaporTheme.warn)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Retry") { [scope] in Task { await refresh(scope) } }.buttonStyle(.ios(.secondary, compact: true))
                }
                .padding(.horizontal, IOSMetric.gutter).padding(.vertical, 8)
            }
            if canStartThread, opening.showing {
                VStack(alignment: .leading, spacing: 10) {
                    TextField("", text: $opening.title, prompt: Text("Thread title").foregroundStyle(VaporTheme.inkSubtle))
                        .font(VaporFont.code(14))
                        .padding(12).background(threadFieldBackground).disabled(opening.creating)
                    TextField("", text: $opening.body, prompt: Text("Opening post").foregroundStyle(VaporTheme.inkSubtle), axis: .vertical)
                        .lineLimit(3...8)
                        .font(VaporFont.code(14))
                        .padding(12).background(threadFieldBackground).disabled(opening.creating)
                    HStack(spacing: 10) {
                        Button("Cancel") { opening.showing = false }
                            .buttonStyle(.ios(.secondary)).disabled(opening.creating)
                        Button("Post") { [scope, opening] in Task { await createThread(on: scope, opening: opening) } }
                            .buttonStyle(.ios(.primary))
                            .disabled(!opening.canSubmit)
                    }
                }
                .font(IOSType.body).foregroundStyle(VaporTheme.ink)
                .padding(IOSMetric.gutter)
                VaporHairline()
            }
            VaporForumWorkspaceView(snapshot: snapshot, selectedThreadId: $selection, filter: $filter,
                drafts: currentDrafts, selectedQuestion: $selectedQuestion, client: readerClient, hostId: readerHost,
                handoff: Binding(get: { store.workspacePageHandoff }, set: { store.workspacePageHandoff = $0 }),
                lastReply: replyReceipt,
                readState: readState, onRetry: { [scope] in await refresh(scope) },
                onAnswerQuestion: answerQuestion, onPostReply: postReply)
                .environment(\.vaporBlobSource, readerClient.map { VaporBlobSource(client: $0, hostId: readerHost) })
                .id(scope)
                .id(currentDrafts.map(ObjectIdentifier.init))
                .id(hostDenied)
        }
        .task(id: scope) {
            suspended = false
            clear()
            #if DEBUG
            if store.isPreview {
                if [.forumInlinePanel, .forumDocuments, .forumWorkflow].contains(IOSPreviewScenario.current) {
                    var fixture = #"""
                    {"tasks":[],"questions":[],"decisions":[],
                     "threads":[{"id":"t","project":"demo","title":"Build report","status":"open","created_by":"Agent","created_at_secs":1,"updated_at_secs":2}],
                     "posts":[{"id":"p","thread_id":"t","project":"demo","author":"Agent","created_at_secs":2,
                        "body":"```vapor-view-v1\n{\"kind\":\"key_value_card\",\"title\":\"Build\",\"rows\":[[\"Target\",\"iPhone\"],[\"Result\",\"Passed\"]]}\n```"}]}
                    """#
                    if IOSPreviewScenario.current == .forumWorkflow {
                        fixture = #"""
                        {"tasks":[],"questions":[],"decisions":[],
                         "threads":[{"id":"t","project":"demo","title":"Software review","status":"open","created_by":"Agent","created_at_secs":1,"updated_at_secs":2}],
                         "posts":[{"id":"p","thread_id":"t","project":"demo","author":"Agent","created_at_secs":2,
                           "body":"[Review the handoff](https://vapor.town/workflows/review-a-change?rev=f90992d54b63112be830b17e1f7dfdf5627a9dfbb6e1928622d33752dcd5a17d#step-summarize)"}]}
                        """#
                    }
                    if let saved = try? JSONDecoder().decode(ForumSnapshot.self, from: Data(fixture.utf8)) {
                        snapshot = saved
                        selection = saved.threads.first?.id
                        #if targetEnvironment(simulator)
                        if IOSPreviewScenario.current == .forumDocuments {
                            let fallback = #"""
                            {"tasks":[],"questions":[],"decisions":[],
                             "threads":[{"id":"unsupported","project":"demo","title":"Other report","status":"open","created_by":"Agent","created_at_secs":3,"updated_at_secs":4}],
                             "posts":[{"id":"u","thread_id":"unsupported","project":"demo","author":"Agent","created_at_secs":4,
                                "body":"```vapor-view-v1\n{\"kind\":\"unsupported\",\"title\":\"Other report\"}\n```"}]}
                            """#
                            if let other = try? JSONDecoder().decode(ForumSnapshot.self, from: Data(fallback.utf8)) {
                                snapshot.threads.append(contentsOf: other.threads)
                                snapshot.posts.append(contentsOf: other.posts)
                            }
                            IOSPreview.writeCheckpoint(store, forumReady: selection == "t" && snapshot.posts.count == 2)
                            return
                        }
                        if IOSPreviewScenario.current == .forumInlinePanel {
                            snapshot.threads.append(contentsOf: olderPreviewThreads)
                            if IOSPreview.illustratedForum {
                                snapshot.posts.append(contentsOf: notificationPosts)
                                selection = nil
                                IOSPreview.writeCheckpoint(store, forumReady: snapshot.posts.count == 15)
                                return
                            }
                        }
                        #endif
                    }
                    IOSPreview.writeCheckpoint(store, forumReady: selection != nil && snapshot.posts.count == 1)
                    return
                }
                if let scenario = IOSPreviewScenario.current,
                   [.offlineForumPrepare, .offlineForumEdit, .offlineForumReopened].contains(scenario) {
                    await replayOfflineForum(scenario)
                }
                return
            }
            #endif
            let target = scope, read = readID
            if let host = store.forumSelection.remoteHost, let cache = store.confirmedCache,
               let saved = await cache.load(SavedForum.self, name: cacheName(host)), current(target), readID == read {
                display(saved.snapshot)
                hostSnapshot = saved.snapshot
                cachedAt = saved.confirmedAt
            }
            if readID == read { await refresh(target) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .vaporPairedWorkspaceSuspended).receive(on: RunLoop.main)) { note in
            guard fromCurrentReplica(note) else { return }
            suspended = true
            store.confirmedCache?.clear()
            clear()
        }
        .onReceive(NotificationCenter.default.publisher(for: .vaporPairedWorkspaceChanged).receive(on: RunLoop.main)) { note in
            guard fromCurrentReplica(note) else { return }
            let target = scope, read = readID
            guard let sender = note.object as? PairedOfflineWorkspace else { return }
            Task {
                guard let status = try? await sender.status(), status.confirmedAt != nil,
                      scope == target, read == readID else { return }
                suspended = false
                _ = await readReplica(target)
            }
        }
    }

    #if DEBUG
    #if targetEnvironment(simulator)
    private var notificationPosts: [ForumPost] {
        let diagram = """
        ## Delivery path

        ```vapor-sketch
        {"layout":"sketch","id":"alerts","width":580,"height":152,"ariaLabel":"The relay forwards alerts to your iPhone.",
        "items":[{"kind":"box","x":18,"y":32,"width":182,"height":88,"text":"Relay"},
        {"kind":"arrow","points":[[214,76],[340,76]]},
        {"kind":"pill","x":354,"y":32,"width":208,"height":88,"color":"purple","text":"iPhone"}]}
        ```
        """
        let rows: [[String: Any]] = (1...14).map { index in
            ["id": "alert-\(index)", "project": "demo", "thread_id": "beta-04", "created_at_secs": index,
             "author": index == 13 ? "Agent" : "Kim",
             "body": index == 13 ? diagram : "Notification check \(index)"]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: rows),
              let posts = try? JSONDecoder().decode([ForumPost].self, from: data) else { return [] }
        return posts
    }

    private var olderPreviewThreads: [ForumThread] {
        let titles = [
            "Plan the beta", "Invite testers", "Review keyboard shortcuts", "Check notifications",
            "Compare weekly reports", "Collect feedback", "Test the camera", "Review offline mode",
            "Check app icons", "Preview the release notes", "Approve translations", "Review sign-in",
            "Test a fresh install", "Check saved drafts", "Confirm the test devices", "Verify the release build"
        ]
        let rows: [[String: Any]] = titles.enumerated().map { index, title in
            ["id": String(format: "beta-%02d", index + 1), "project": "demo", "title": title,
             "status": "open", "created_by": index.isMultiple(of: 2) ? "Kim" : "Riley",
             "created_at_secs": 1, "updated_at_secs": 1]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: rows),
              let threads = try? JSONDecoder().decode([ForumThread].self, from: data) else { return [] }
        return threads
    }
    #endif

    private func replayOfflineForum(_ scenario: IOSPreviewScenario) async {
        let title = "Release checklist"
        let text = "The signed build is ready for the next device."
        do {
            let fixture = try PairedOfflineWorkspace.openJourneyFixture()
            if scenario == .offlineForumPrepare {
                let status = try await fixture.status()
                IOSPreview.writeCheckpoint(store, forumReady: status.confirmedAt == nil && status.pending == 0)
                return
            }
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
        readID = UUID()
        writeID = nil
        lastReply = nil
        snapshot = ForumSnapshot()
        hostSnapshot = nil
        selection = nil
        selectedQuestion = nil
        filter = ""
        firstRead = .loading
        failure = nil
        cachedAt = nil
        pending = 0
    }

    private func handleForumDenial(_ error: Error) -> Bool {
        if case VaporClientError.httpError(statusCode: 403, _) = error {
            // Keep the pairing and other Macs. Only a fresh host read may restore this view.
            if let host = store.forumSelection.remoteHost {
                store.confirmedCache?.clear(name: cacheName(host))
            }
            clear()
            store.forumDrafts.clear()
            hostDenied = true
            firstRead = .failed(error.companionDescription)
            return true
        }
        guard store.handleReadAccessError(error) else { return false }
        clear()
        return true
    }

    private func display(_ next: ForumSnapshot) {
        if let id = selection, let thread = snapshot.threads.first(where: { SessionIdentity.same($0.id, id) }),
           !next.containsThread(thread) { selection = nil }
        if let id = selectedQuestion, let question = snapshot.questions.first(where: { SessionIdentity.same($0.id, id) }),
           !next.questions.contains(where: {
               SessionIdentity.same($0.id, id) && SessionIdentity.same($0.project, question.project)
                   && SessionIdentity.same($0.question, question.question)
           }) { selectedQuestion = nil }
        snapshot = next
    }

    @discardableResult
    private func readReplica(_ target: ForumConnection) async -> Bool {
        let read = readID
        guard current(target), !hostDenied, let replica = try? PairedOfflineWorkspace.open(for: target.mode),
              let status = try? await replica.status(), let confirmed = status.confirmedAt,
              let local = try? await replica.forum(), current(target), read == readID else { return false }
        pending = status.pending
        if target.hostId == nil {
            hostSnapshot = nil
            display(local)
            cachedAt = confirmed
        } else if let hostSnapshot {
            display(hostSnapshot.mergingPairedForum(local))
        }
        return true
    }

    private func refresh(_ target: ForumConnection) async {
        guard current(target) else { return }
        firstRead = .loading
        let read = UUID()
        readID = read
        let paired = await readReplica(target)
        guard current(target), readID == read else { return }
        if paired, target.hostId == nil {
            failure = nil
            return
        }
        guard let host = store.forumSelection.remoteHost else {
            firstRead = .disconnected
            return
        }
        let client = store.client
        let visit = store.accountVisit
        do {
            let loaded = try await client.fetchForumSnapshot(hostId: host)
            guard current(target), readID == read else { return }
            guard visit == store.accountVisit else { firstRead = .disconnected; return }
            hostDenied = false
            store.forumDrafts.confirm(host: host)
            display(loaded)
            hostSnapshot = loaded
            cachedAt = nil
            store.confirmedCache?.save(SavedForum(snapshot: loaded, confirmedAt: Date()), name: cacheName(host))
            _ = await readReplica(target)
            if current(target), readID == read { failure = nil }
        } catch {
            guard current(target), readID == read else { return }
            guard visit == store.accountVisit else { firstRead = .disconnected; return }
            if handleForumDenial(error) { return }
            if readState == .ready { failure = error.companionDescription }
            else { firstRead = .failed(error.companionDescription) }
        }
    }

    private var answerQuestion: (@MainActor (ForumQuestion, String, Bool) async -> Bool)? {
        guard let drafts = currentDrafts else { return nil }
        return { [scope] question, answer, keep in
            await submit(.answer(question, .init(answer: answer, keepDecision: keep)), to: scope, from: drafts)
        }
    }

    private var postReply: (@MainActor (ForumThread, String) async -> Bool)? {
        guard let drafts = currentDrafts else { return nil }
        return { [scope] thread, text in
            await submit(.reply(thread, text), to: scope, from: drafts)
        }
    }

    private func submit(_ write: CompanionForumWrite, to target: ForumConnection, from drafts: ForumDrafts) async -> Bool {
        guard current(target), currentDrafts === drafts, writeID == nil, write.matches(snapshot) else { return false }
        let id = UUID()
        writeID = id
        defer { if writeID == id { writeID = nil } }
        let client = store.client
        let visit = store.accountVisit
        let pending: (@MainActor () -> Bool)?
        if case let .reply(thread, text) = write {
            pending = drafts.pendingReply(project: thread.project, thread: thread.id, text: text)
        } else { pending = nil }
        do {
            let receipt: ForumReplyReceipt?
            if let replica = try? PairedOfflineWorkspace.open(for: target.mode),
               case let (true, localReply) = try await replica.saveIfPresent(write) {
                receipt = localReply
                if current(target), writeID == id {
                    failure = nil
                    _ = await readReplica(target)
                }
            } else {
                guard current(target), currentDrafts === drafts, writeID == id, visit == store.accountVisit,
                      let host = store.forumSelection.remoteHost, store.state.uniqueHost(host)?.online == true,
                      cachedAt == nil, let hostSnapshot, write.matches(hostSnapshot), write.matches(snapshot) else {
                    throw CocoaError(.fileReadNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "Reconnect to this host to load this discussion before posting."])
                }
                receipt = try await write.send(using: client, host: host)
                guard current(target), writeID == id, visit == store.accountVisit else {
                    return store.forumDrafts.retains(drafts) && pending?() == true
                }
                await refresh(target)
            }
            // The phone saved the write or the Mac acknowledged it before the refresh.
            // Settle the original editor without showing its receipt on a new visit.
            guard current(target), writeID == id else { return store.forumDrafts.retains(drafts) }
            lastReply = receipt.map { (ObjectIdentifier(drafts), $0) }
            return true
        } catch {
            guard current(target), writeID == id, visit == store.accountVisit else { return false }
            if !handleForumDenial(error) { failure = error.companionDescription }
            return false
        }
    }

    private func createThread(on target: ForumConnection, opening: CompanionForumDrafts.Opening) async {
        guard current(target), canStartThread, target.hostId == nil, writeID == nil,
              opening === store.forumDrafts.opening, opening.showing, opening.canSubmit else { return }
        let id = UUID()
        writeID = id
        defer { if writeID == id { writeID = nil } }
        do {
            let replica = try PairedOfflineWorkspace.open(for: target.mode)
            try await opening.submit { title, body in
                _ = try await replica.post(project: "", thread: nil, title: title, body: body)
            }
            guard current(target), writeID == id else { return }
            failure = nil
            await readReplica(target)
        } catch { if current(target), writeID == id { failure = error.companionDescription } }
    }
}
