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

    @MainActor
    func readLocation(using client: VaporClient, runCLI: @MainActor ([String], DaemonEndpoint) async throws -> Data = CloudHostLinker.runInstalledCLI) async throws -> ForumPostLocation {
        guard client.mode == connection.mode, ForumPostReference.accepts(postID) else { throw VaporClientError.invalidURL }
        switch client.mode {
        case .cloudRelay:
            return try await client.fetchPairedForumPostLocation(id: postID, project: project, hostId: host)
        case .local(let endpoint):
            // The CLI owns local authorization. Never direct its credential at a custom endpoint.
            guard endpoint == .defaultLocal else { throw VaporClientError.invalidURL }
            let data = try await runCLI(["forum", "show", "post/" + postID, "--location-json"], endpoint)
            return try JSONDecoder().decode(ForumPostLocation.self, from: data)
        }
    }

    var request: DispatchRequest {
        DispatchRequest(prompt: "The person asked for this in Forum: run `vapor forum show post/\(postID)`",
                        project: project, cwd: cwd, hostId: host)
    }
}

struct ForumSessionConfirmation: Equatable {
    let id = UUID()
    let target: ForumSessionTarget
}

extension PoolStore {
    private var currentForumConnection: ForumConnection {
        ForumConnection(mode: connectionMode, hostId: state.selectedHostId)
    }

    private func forumSessionTarget(postID: String, projects: [ProjectInfo]) -> ForumSessionTarget? {
        guard allowConnections, isConnected, !state.subscriptionRequired, forumConnection == currentForumConnection,
              ForumPostReference.accepts(postID) else { return nil }
        let matches = forumSnapshot.posts.filter { $0.id == postID }
        guard matches.count == 1, let post = matches.first, post.threadId == selectedForumThreadId else { return nil }
        let threads = forumSnapshot.threads.filter { $0.id == post.threadId }
        guard threads.count == 1, threads.first?.project == post.project, !post.project.isEmpty else { return nil }
        let local = connectionMode.isLocalLoopback
        guard let host = state.selectedHostId ?? (local && state.hosts.count == 1 ? state.hosts[0].hostId : nil),
              !host.isEmpty, state.hosts.contains(where: { $0.hostId == host && $0.online }) else { return nil }
        let candidates = projects.filter {
            $0.name.caseInsensitiveCompare(post.project) == .orderedSame
                && ($0.hostId == host || (local && state.hosts.count == 1 && $0.hostId == nil))
        }
        guard candidates.count == 1, let candidate = candidates.first, candidate.name == post.project,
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
              target.threadID == post.threadId, target.project == post.project else {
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
        let destination = client
        // Verify both the host's reader and the exact working folder before spending fuel.
        // A daemon without the reader cannot give the new session the referenced post.
        do {
            async let read = target.readLocation(using: destination)
            async let catalog = destination.fetchProjects()
            let (stored, projects) = try await (read, catalog)
            guard !Task.isCancelled, forumSessionConfirmation == confirmation else { return }
            guard stored.host == target.host, stored.post.id == target.postID,
                  stored.post.threadId == target.threadID, stored.post.project == target.project,
                  forumSessionTarget(postID: target.postID, projects: projects) == target else {
                cancelForumSession(confirmation)
                showNotice(VaporNotice(tone: .warning, message: "The post or its project changed. Open the post again."))
                return
            }
        } catch {
            guard !Task.isCancelled, forumSessionConfirmation == confirmation else { return }
            cancelForumSession(confirmation)
            showNotice(VaporNotice(tone: .warning, message: "This host could not open the Forum post. Refresh Forum and check that Vapor is up to date on the host."))
            return
        }
        // Consume the gesture before POST. An unanswered start must never resend itself.
        cancelForumSession(confirmation)
        do {
            var task = try await destination.dispatchTask(target.request).task
            guard target.connection == currentForumConnection else { return }
            guard (task.hostId == nil || task.hostId == target.host), task.project == target.project, task.cwd == target.cwd else {
                refreshTasksAndProjects()
                showNotice(VaporNotice(tone: .warning, message: "Vapor could not confirm the session in this project. Check Sessions before starting another."))
                return
            }
            task.hostId = target.host
            acceptDispatchedTask(task, hostId: target.host)
            refreshTasksAndProjects()
            showNotice(VaporNotice(tone: .success, message: "Started a session in \(target.project)."))
        } catch {
            guard target.connection == currentForumConnection else { return }
            if Self.dispatchFailureCause(error).mayStillStart {
                refreshTasksAndProjects()
                showNotice(VaporNotice(tone: .warning, message: "The host has not confirmed the start. Check Sessions before starting another."))
            } else {
                showNotice(VaporNotice(tone: .warning, message: "The session could not start. " + error.localizedDescription))
            }
        }
    }
}
