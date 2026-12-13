// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
#if canImport(VaporCoreBindings)
import VaporCoreBindings
#endif

public extension Notification.Name {
    static let vaporPairedWorkspaceSuspended = Self("town.vapor.paired-workspace-suspended")
    static let vaporPairedWorkspaceChanged = Self("town.vapor.paired-workspace-changed")
}

public struct PairedWorkspaceStatus: Sendable, Equatable {
    public let confirmedAt: Date?
    public let pending: UInt64
}

public actor PairedOfflineWorkspace {
    #if canImport(VaporCoreBindings)
    private let native: SurfaceReplica
    private let origin: URL
    private let bearer: String
    private var active: UUID?
    private var running = false
    private var hasMore = false
    private var lastRelaySequence: UInt64 = 0
    private var revision: UInt64 = 0
    private var suspensionRevision: UInt64 = 0
    private var sleepTask: Task<Void, Error>?

    init(native: SurfaceReplica, origin: URL, bearer: String) {
        self.native = native
        self.origin = origin
        self.bearer = bearer
    }
    #endif

    #if DEBUG && os(iOS)
    /// Only the simulator journey supplies a previously confirmed, synthetic SQLite file.
    public static func openJourneyFixture() throws -> PairedOfflineWorkspace {
        #if canImport(VaporCoreBindings)
        let documents = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
        let path = documents.appendingPathComponent("journey-forum.sqlite").path
        guard FileManager.default.fileExists(atPath: path) else { throw CocoaError(.fileNoSuchFile) }
        let core = try SurfaceReplica.open(deviceId: "journey-phone", path: path)
        return PairedOfflineWorkspace(native: core, origin: URL(fileURLWithPath: "/"), bearer: "")
        #else
        throw DevicePluginRuntimeError.unavailable
        #endif
    }
    #endif

    public func status() throws -> PairedWorkspaceStatus {
        #if canImport(VaporCoreBindings)
        let state = try native.status()
        return .init(confirmedAt: state.lastSyncSecs > 0 ? Date(timeIntervalSince1970: Double(state.lastSyncSecs)) : nil, pending: state.pending)
        #else
        throw DevicePluginRuntimeError.unavailable
        #endif
    }

    public func forum(project: String = "") throws -> ForumSnapshot {
        #if canImport(VaporCoreBindings)
        return try JSONDecoder().decode(ForumSnapshot.self, from: Data(native.forum(project: project).utf8))
        #else
        throw DevicePluginRuntimeError.unavailable
        #endif
    }

    @discardableResult
    public func post(project: String, thread: String?, title: String = "", body: String) throws -> String {
        #if canImport(VaporCoreBindings)
        let id = try native.post(project: project, thread: thread, title: title, body: body)
        edited()
        return id
        #else
        throw DevicePluginRuntimeError.unavailable
        #endif
    }

    public func answer(question: String, text: String, keep: Bool) throws {
        #if canImport(VaporCoreBindings)
        try native.answer(id: question, text: text, keep: keep)
        edited()
        #else
        throw DevicePluginRuntimeError.unavailable
        #endif
    }

    public func history(host: String, query: String, cursor: SessionHistoryCursor?, limit: Int) throws -> SessionHistoryPage {
        #if canImport(VaporCoreBindings)
        guard (1...50).contains(limit) else { throw VaporClientError.invalidResponse }
        let json = try native.history(host: host, query: query, beforeTime: cursor?.updatedAtSecs, beforeId: cursor?.id, limit: UInt32(limit))
        return try JSONDecoder().decode(SessionHistoryPage.self, from: Data(json.utf8))
        #else
        throw DevicePluginRuntimeError.unavailable
        #endif
    }

    // A digest from a selected host must be resolved by that host's authenticated route.
    public func icon(sha256: String, hostId: String?) throws -> Data? {
        guard hostId == nil else { return nil }
        #if canImport(VaporCoreBindings)
        return try native.icon(sha256: sha256)
        #else
        throw DevicePluginRuntimeError.unavailable
        #endif
    }

    public func suspendAccess() throws {
        #if canImport(VaporCoreBindings)
        suspensionRevision &+= 1
        try native.suspendAccess()
        NotificationCenter.default.post(name: .vaporPairedWorkspaceSuspended, object: self)
        #endif
    }

    #if canImport(VaporCoreBindings)
    private func notifyViews() {
        NotificationCenter.default.post(name: .vaporPairedWorkspaceChanged, object: self)
    }

    private func edited() {
        notifyViews()
        revision &+= 1
        sleepTask?.cancel()
    }
    #endif

    /// The relay announces committed writes. Pull the authorized page using our own stored cursor.
    public func wakeForRelay(through sequence: UInt64?) {
        #if canImport(VaporCoreBindings)
        guard active != nil else { return }
        if let sequence {
            guard sequence > lastRelaySequence else { return }
            lastRelaySequence = sequence
        } else {
            lastRelaySequence = 0
        }
        revision &+= 1
        sleepTask?.cancel()
        #endif
    }

    /// Syncs a bounded batch. Unconfirmed writes survive errors and background cancellation.
    public func synchronize() async throws {
        #if canImport(VaporCoreBindings)
        guard !running else { hasMore = true; return }
        running = true
        defer { running = false }
        for _ in 0..<4 {
            try Task.checkCancellation()
            let previousSuspension = suspensionRevision
            let hadAccess = try native.status().lastSyncSecs > 0
            let result: ReplicaSyncResult
            do { result = try await native.synchronize(endpoint: origin.absoluteString, bearer: bearer) }
            catch {
                if hadAccess, !Task.isCancelled, previousSuspension == suspensionRevision,
                   (try? native.status().lastSyncSecs) == 0 {
                    NotificationCenter.default.post(name: .vaporPairedWorkspaceSuspended, object: self,
                        userInfo: ["accessInvalidated": true])
                }
                throw error
            }
            if (401...403).contains(result.status) {
                NotificationCenter.default.post(name: .vaporPairedWorkspaceSuspended, object: self,
                    userInfo: ["status": Int(result.status)])
                throw VaporClient.classifyHTTPError(statusCode: Int(result.status), data: Data())
            }
            hasMore = result.more || result.status == 409
            if result.status == 409 { return }
            notifyViews()
            if let error = result.writeError { throw NSError(domain: "VaporSync", code: 1, userInfo: [NSLocalizedDescriptionKey: error]) }
            if !result.more { return }
        }
        #else
        throw DevicePluginRuntimeError.unavailable
        #endif
    }

    /// One lifecycle-owned task. Cancelling it stops subsequent reads, retries and reconnects.
    public func runWhileActive() async {
        #if canImport(VaporCoreBindings)
        let id = UUID()
        sleepTask?.cancel()
        active = id
        defer { if active == id { active = nil; sleepTask = nil } }
        var retry = 2
        while !Task.isCancelled, active == id {
            let startedRevision = revision
            let interval: Int
            do {
                try await synchronize()
                retry = 2
                interval = hasMore ? 2 : 300
            } catch is CancellationError { return }
            catch VaporClientError.unauthorized { return }
            catch VaporClientError.subscriptionRequired { return }
            catch VaporClientError.httpError(statusCode: 403, message: _) { return }
            catch {
                interval = retry
                retry = min(120, retry * 2)
            }
            guard active == id, !Task.isCancelled else { return }
            if revision != startedRevision { continue }
            let sleeper = Task { try await Task.sleep(for: .seconds(interval)) }
            sleepTask = sleeper
            await withTaskCancellationHandler {
                _ = await sleeper.result
            } onCancel: { sleeper.cancel() }
            if active == id { sleepTask = nil }
        }
        #endif
    }
}

public extension ForumSnapshot {
    /// The selected host grants the set of visible discussions. A paired replica may add replies
    /// to those threads and answers to those questions while the host is disconnected.
    func mergingPairedForum(_ local: ForumSnapshot) -> ForumSnapshot {
        struct Key: Hashable {
            let project: Data
            let id: Data
            init(_ project: String, _ id: String) {
                self.project = Data(project.utf8)
                self.id = Data(id.utf8)
            }
        }
        var result = self
        let threadsHere = Set(threads.map { Key($0.project, $0.id) })
        var knownPosts = Set(posts.map { Data($0.id.utf8) })
        result.posts.append(contentsOf: local.posts.filter {
            threadsHere.contains(Key($0.project, $0.threadId)) && knownPosts.insert(Data($0.id.utf8)).inserted
        })
        let answers = Dictionary(local.questions.map { (Key($0.project, $0.id), $0) }, uniquingKeysWith: { first, _ in first })
        result.questions = questions.map { old in
            guard let next = answers[Key(old.project, old.id)], next.question.utf8.elementsEqual(old.question.utf8),
                  next.updatedAt >= old.updatedAt, next.answer != nil else { return old }
            return next
        }
        let kept = Set(result.questions.compactMap { question in question.keptDecisionId.map { Key(question.project, $0) } })
        var knownDecisions = Set(decisions.map { Data($0.id.utf8) })
        result.decisions.append(contentsOf: local.decisions.filter {
            kept.contains(Key($0.project, $0.id)) && knownDecisions.insert(Data($0.id.utf8)).inserted
        })
        return result
    }
}
