// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// A Field follows a particular record even when session IDs or project names repeat on another host.
public struct FieldSubject: Hashable, Sendable {
    public enum Kind: Hashable, Sendable { case session, mission }
    public let kind: Kind
    public let id: String
    public let host: String?
    public let project: String

    // spec[impl field.forum.discussions]
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.kind == rhs.kind && SessionIdentity.same(lhs.id, rhs.id)
            && SessionIdentity.same(lhs.host, rhs.host) && SessionIdentity.same(lhs.project, rhs.project)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(kind)
        hasher.combine(Data(id.utf8))
        hasher.combine(host.map { Data($0.utf8) })
        hasher.combine(Data(project.utf8))
    }

    public init(kind: Kind, id: String, host: String?, project: String) {
        self.kind = kind
        self.id = id
        self.host = host
        self.project = project
    }

    public init(_ task: TaskRecord, mode: RelayConnectionMode, hosts: [HostSummary]) {
        let localHost = mode.isLocalLoopback && hosts.count == 1 && hosts[0].online ? hosts[0].hostId : nil
        self.init(kind: .session, id: task.id, host: task.hostId ?? localHost, project: task.project)
    }

    public init(_ mission: VaporMission) {
        self.init(kind: .mission, id: mission.id, host: mission.host, project: mission.brief.project)
    }

    var forumHost: String? {
        guard !id.isEmpty, project != "*", !project.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let host, !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return host
    }

    public func permits(_ mode: RelayConnectionMode, projects: [ProjectInfo]) -> Bool {
        guard let host = forumHost else { return false }
        guard mode.isLocalLoopback || (mode.isCloudRelay && mode.bearerToken != nil) else { return false }
        return projects.filter { row in
            SessionIdentity.same(row.name, project) &&
                (SessionIdentity.same(row.hostId, host) || mode.isLocalLoopback && row.hostId == nil)
        }.count == 1
    }

    #if os(macOS) || os(iOS)
    public func read(using client: VaporClient, projects: [ProjectInfo]) async throws -> ForumSnapshot {
        guard permits(client.mode, projects: projects), let host else { throw VaporClientError.invalidResponse }
        if client.mode.isLocalLoopback {
            let hosts = try await client.fetchHosts()
            guard hosts.count == 1, SessionIdentity.same(hosts[0].hostId, host) else { throw VaporClientError.invalidResponse }
        }
        try Task.checkCancellation()
        let request = try client.buildForumSnapshotRequest(project: project, hostId: host)
        let data = try await client.executeRaw(request, responseLimit: 4 * 1024 * 1024)
        try Task.checkCancellation()
        let result = try JSONDecoder().decode(ForumSnapshot.self, from: data)
        guard let page = projectPage(result) else { throw VaporClientError.invalidResponse }
        return page
    }
    #endif

    public func projectPage(_ snapshot: ForumSnapshot) -> ForumSnapshot? {
        let threads = Set(snapshot.threads.map(\.id))
        guard threads.count == snapshot.threads.count,
              snapshot.threads.allSatisfy({ SessionIdentity.same($0.project, project) }),
              snapshot.posts.allSatisfy({ SessionIdentity.same($0.project, project) }),
              snapshot.tasks.allSatisfy({ SessionIdentity.same($0.project, project) }),
              snapshot.questions.allSatisfy({ SessionIdentity.same($0.project, project) }),
              snapshot.decisions.allSatisfy({ SessionIdentity.same($0.project, project) }) else { return nil }
        // The reader independently pages its newest threads and oldest posts. A post
        // whose thread is outside this page has no visible thread to attach to.
        var page = snapshot
        page.posts.removeAll { post in
            guard let index = threads.firstIndex(of: post.threadId) else { return true }
            return !SessionIdentity.same(threads[index], post.threadId)
        }
        return page
    }
}

public enum FieldPanelLayout {
    /// Leave the conversation, its title and the reply field usable after a
    /// resize, including when the keyboard reduces the available height.
    public static func height(available: Double, preferred: Double? = nil) -> Double {
        let maximum = max(0, available - 240)
        return min(maximum, max(140, preferred ?? available * 0.4))
    }
}
