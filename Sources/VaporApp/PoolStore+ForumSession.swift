// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporMacCore

struct ForumSessionTarget: Equatable {
    let connection: ForumConnection
    let host: String
    let postID: String
    let threadID: String
    let project: String
    let cwd: String

    // Canonically equivalent spellings can name different hosts and folders.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.connection == rhs.connection && SessionIdentity.same(lhs.host, rhs.host)
            && SessionIdentity.same(lhs.postID, rhs.postID) && SessionIdentity.same(lhs.threadID, rhs.threadID)
            && SessionIdentity.same(lhs.project, rhs.project) && SessionIdentity.same(lhs.cwd, rhs.cwd)
    }

    typealias CLIRunner = @MainActor ([String], Data, DaemonEndpoint) async throws -> Data

    @MainActor
    private func localCommand(_ arguments: [String], input: Data = Data(), runCLI: CLIRunner) async throws -> Data {
        // The CLI owns local authorization. Never direct its credential at a custom endpoint.
        guard case .local(let endpoint) = connection.mode, endpoint == .defaultLocal else { throw VaporClientError.invalidURL }
        return try await runCLI(arguments, input, endpoint)
    }

    @MainActor
    func readLocation(using client: VaporClient, runCLI: CLIRunner = CloudHostLinker.runInstalledCLI) async throws -> ForumPostLocation {
        guard client.mode == connection.mode, ForumPostReference.accepts(postID) else { throw VaporClientError.invalidURL }
        if client.mode.isCloudRelay {
            return try await client.fetchPairedForumPostLocation(id: postID, project: project, hostId: host)
        }
        let data = try await localCommand(["forum", "show", "post/" + postID, "--location-json"], runCLI: runCLI)
        return try JSONDecoder().decode(ForumPostLocation.self, from: data)
    }

    @MainActor
    func dispatch(using client: VaporClient, runCLI: CLIRunner = CloudHostLinker.runInstalledCLI) async throws -> DispatchResponse {
        guard client.mode == connection.mode, ForumPostReference.accepts(postID) else { throw VaporClientError.invalidURL }
        let confirmed = ForumPostDispatchRequest(hostId: host, threadId: threadID, project: project, cwd: cwd)
        if client.mode.isCloudRelay {
            return try await client.dispatchPairedForumPost(id: postID, confirmed: confirmed)
        }
        let data = try await localCommand(["forum", "start", "post/" + postID, "--json-stdin"],
                                          input: JSONEncoder().encode(confirmed), runCLI: runCLI)
        return try JSONDecoder().decode(DispatchResponse.self, from: data)
    }
}

struct ForumSessionConfirmation: Equatable {
    let id = UUID()
    let target: ForumSessionTarget
}

/// A start receipt identifies a post, never its contents. Only the current
/// connection's snapshot can supply the body shown beside a session.
struct ForumStart {
    let created: UInt64
    let post: String
    let thread: String
    let project: String
    let folder: String
}

extension PoolStore {
    // spec[impl forum.human.starts-session]
    func forumSource(for task: TaskRecord) -> ForumPost? {
        guard let start = forumStarts[task.hostIdentity], start.created == task.createdAtSecs,
              SessionIdentity.same(start.project, task.project), SessionIdentity.same(start.folder, task.cwd),
              forumConnection == currentForumConnection, forumReadState == .ready,
              SessionIdentity.same(currentForumConnection.hostId, task.hostId) else { return nil }
        guard let post = uniqueForumPost(start.post), SessionIdentity.same(post.threadId, start.thread),
              SessionIdentity.same(post.project, task.project) else { return nil }
        return post
    }

    private func uniqueForumPost(_ postID: String) -> ForumPost? {
        let matches = forumSnapshot.posts.filter { SessionIdentity.same($0.id, postID) }
        guard matches.count == 1, let post = matches.first, !post.project.isEmpty else { return nil }
        let threads = forumSnapshot.threads.filter { SessionIdentity.same($0.id, post.threadId) }
        guard threads.count == 1, let thread = threads.first, SessionIdentity.same(thread.project, post.project) else { return nil }
        return post
    }

    private func forumSessionTarget(postID: String, projects: [ProjectInfo]) -> ForumSessionTarget? {
        guard allowConnections, isConnected, !state.subscriptionRequired, forumConnection == currentForumConnection,
              ForumPostReference.accepts(postID) else { return nil }
        guard let post = uniqueForumPost(postID), SessionIdentity.same(post.threadId, selectedForumThreadId) else { return nil }
        let local = connectionMode.isLocalLoopback
        guard local || state.selectedHostId != nil, let host = currentForumConnection.hostId,
              state.uniqueHost(host)?.online == true else { return nil }
        let candidates = projects.filter {
            $0.name.caseInsensitiveCompare(post.project) == .orderedSame
                && (SessionIdentity.same($0.hostId, host) || (local && state.hosts.count == 1 && $0.hostId == nil))
        }
        guard candidates.count == 1, let candidate = candidates.first, SessionIdentity.same(candidate.name, post.project),
              !post.project.hasPrefix("@"), post.project == post.project.trimmingCharacters(in: .whitespacesAndNewlines),
              candidate.path.hasPrefix("/"), candidate.path == candidate.path.trimmingCharacters(in: .whitespacesAndNewlines)
        else { return nil }
        let cwd = candidate.path
        return ForumSessionTarget(connection: currentForumConnection, host: host, postID: postID, threadID: post.threadId,
                                  project: post.project, cwd: cwd)
    }

    // spec[impl forum.human.starts-session] spec[impl ui.action.confirm-spend]
    func requestForumSession(from post: ForumPost) {
        guard !startingForumSession else { return }
        forumSessionConfirmation = nil
        guard let target = forumSessionTarget(postID: post.id, projects: state.projects),
              SessionIdentity.same(target.threadID, post.threadId), SessionIdentity.same(target.project, post.project) else {
            showNotice(VaporNotice(tone: .warning, message: "Choose a connected host with this post’s project, then open the post again."))
            return
        }
        guard !explainMissingRexIfNeeded() else { return }
        forumSessionConfirmation = ForumSessionConfirmation(target: target)
    }

    func cancelForumSession(_ confirmation: ForumSessionConfirmation) {
        if forumSessionConfirmation == confirmation { forumSessionConfirmation = nil }
    }

    func confirmForumSession(_ confirmation: ForumSessionConfirmation) async {
        guard !startingForumSession, forumSessionConfirmation == confirmation else { return }
        let target = confirmation.target
        guard forumSessionTarget(postID: target.postID, projects: state.projects) == target else {
            cancelForumSession(confirmation)
            showNotice(VaporNotice(tone: .warning, message: "The post or its project changed. Open the post again."))
            return
        }
        startingForumSession = true
        defer { startingForumSession = false }
        let visit = forumActionVisit
        let destination = client
        // Verify both the host's reader and the exact working folder before spending fuel.
        // A daemon without the reader cannot give the new session the referenced post.
        do {
            async let read = target.readLocation(using: destination)
            async let catalog = destination.fetchProjects()
            let (stored, projects) = try await (read, catalog)
            guard !Task.isCancelled, forumSessionConfirmation == confirmation else { return }
            guard SessionIdentity.same(stored.host, target.host), SessionIdentity.same(stored.post.id, target.postID),
                  SessionIdentity.same(stored.post.threadId, target.threadID), SessionIdentity.same(stored.post.project, target.project),
                  forumSessionTarget(postID: target.postID, projects: projects) == target else {
                cancelForumSession(confirmation)
                showNotice(VaporNotice(tone: .warning, message: "The post or its project changed. Open the post again."))
                return
            }
        } catch {
            guard !Task.isCancelled, forumSessionConfirmation == confirmation else { return }
            cancelForumSession(confirmation)
            if handleForumDenial(error) { return }
            showNotice(VaporNotice(tone: .warning, message: "This host could not open the Forum post. Refresh Forum and check that Vapor is up to date on the host."))
            return
        }
        // Consume the gesture before POST. An unanswered start must never resend itself.
        cancelForumSession(confirmation)
        do {
            let response = try await target.dispatch(using: destination)
            guard target.connection == currentForumConnection, visit == forumActionVisit else { return }
            var task = response.task
            guard response.confirmsLaunch(on: target.host, allowMissingHost: true),
                  SessionIdentity.same(task.project, target.project), SessionIdentity.same(task.cwd, target.cwd) else {
                refreshTasksAndProjects()
                showNotice(VaporNotice(tone: .warning, message: "Vapor could not confirm the session in this project. Check Sessions before starting another."))
                return
            }
            task.hostId = target.host
            forumStarts[task.hostIdentity] = ForumStart(created: task.createdAtSecs, post: target.postID,
                                                       thread: target.threadID, project: target.project, folder: target.cwd)
            acceptDispatchedTask(task, hostId: target.host)
            refreshTasksAndProjects()
            showNotice(VaporNotice(tone: .success, message: "Started a session in \(target.project)."))
        } catch {
            guard target.connection == currentForumConnection, visit == forumActionVisit else { return }
            if handleForumDenial(error) { return }
            switch error {
            case VaporClientError.httpError(let status, _) where (400..<500).contains(status) && status != 408:
                showNotice(VaporNotice(tone: .warning, message: "The host refused the start. Refresh Forum and check the project before trying again."))
            default:
                refreshTasksAndProjects()
                showNotice(VaporNotice(tone: .warning, message: "The host has not confirmed the start. Check Sessions before starting another."))
            }
        }
    }
}
