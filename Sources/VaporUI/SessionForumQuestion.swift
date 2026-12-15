// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

/// The daemon launches a Mission pass with the pass ID as the task ID.
/// Its checkpoint names a question it depends on, regardless of who asked it.
// spec[ref field.forum.discussions]
struct SessionQuestionPass: Hashable, Sendable {
    private let subject: FieldSubject
    private let mode: RelayConnectionMode
    private let mission: String
    private let createdAt: UInt64
    // A checkpoint can arrive while the detail stays open. Ignore streaming
    // changes to the headline, title, and update time.
    private enum Activity: Hashable { case running, waiting, idle, finished }
    private let activity: Activity

    init?(_ task: TaskRecord, mode: RelayConnectionMode) {
        guard let facet = task.facets["vapor.mission"],
              let mission = facet["mission_id"]?.stringValue, MissionWire.accepts(id: mission),
              MissionWire.accepts(id: task.id), SessionIdentity.same(facet["run_id"]?.stringValue, task.id),
              task.origin == nil || task.origin == .dispatch,
              let host = task.hostId, host != "*", !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              task.project != "*", !task.project.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              mode.isLocalLoopback || mode.bearerToken != nil else { return nil }
        subject = FieldSubject(kind: .session, id: task.id, host: host, project: task.project)
        self.mode = mode
        self.mission = mission
        createdAt = task.createdAtSecs
        if task.needsYou {
            activity = .waiting
        } else {
            activity = switch task.state {
            case .launching, .working: .running
            case .waiting: .waiting
            case .idle: .idle
            case .exited, .failed, .unknown: .finished
            }
        }
    }

    enum Page: Equatable {
        case absent, older(String), opened(ForumQuestion)
    }

    func read(after: String? = nil, using client: VaporClient) async throws -> Page {
        try Task.checkCancellation()
        guard mode == client.mode, let host = subject.host else { throw VaporClientError.invalidResponse }
        let page = try await client.missionPasses(host: host, mission: mission, after: after)
        try Task.checkCancellation()
        guard let pass = page.passes.first(where: { SessionIdentity.same($0.id, subject.id) }) else {
            return page.nextCursor.map(Page.older) ?? .absent
        }
        guard pass.launchClaimed, SessionIdentity.same(pass.project, subject.project),
              let wake = pass.checkpoint?.nextWake, wake.kind == .question,
              let id = wake.questionId, MissionWire.accepts(id: id) else { return .absent }
        let question = try await client.missionQuestion(host: host, project: subject.project, id: id)
        try Task.checkCancellation()
        return .opened(question)
    }
}

public extension View {
    /// Attach to the selected session's header. A nil client closes the reader.
    func sessionForumQuestion(task: TaskRecord, client: VaporClient?) -> some View {
        modifier(SessionForumQuestion(source: client.flatMap { SessionQuestionPass(task, mode: $0.mode) },
                                      client: client))
    }
}

private struct SessionForumQuestion: ViewModifier {
    let source: SessionQuestionPass?
    let client: VaporClient?

    private enum Phase {
        case loading(String?), retry(String?), ready(SessionQuestionPass.Page)
    }
    @State private var result: (source: SessionQuestionPass, phase: Phase)?

    func body(content: Content) -> some View {
        // Attach the first read to visible content. An empty row would either
        // suppress its task or leave an extra gap in sessions without a question.
        content.task(id: source) {
            result = nil
            guard let source, let client else { return }
            await read(source, using: client, after: nil)
        }
        if let result, result.source == source, let client {
            Group {
                switch result.phase {
                case .loading(let cursor):
                    Text("Checking Forum…").foregroundStyle(VaporTheme.inkMuted)
                        .task { await read(result.source, using: client, after: cursor) }
                case .retry(let cursor):
                    Button("Retry Forum lookup") { self.result = (result.source, .loading(cursor)) }
                case .ready(.absent):
                    EmptyView()
                case .ready(.older(let cursor)):
                    Button("Check older passes") { self.result = (result.source, .loading(cursor)) }
                case .ready(.opened(let question)):
                    Question(question: question).id(result.source)
                }
            }
            .buttonStyle(VaporActionButtonStyle(variant: .secondary))
            .accessibilityIdentifier("vapor.session.forum.question")
        }
    }

    private func read(_ source: SessionQuestionPass, using client: VaporClient, after cursor: String?) async {
        let page = try? await source.read(after: cursor, using: client)
        guard !Task.isCancelled else { return }
        result = (source, page.map(Phase.ready) ?? .retry(cursor))
    }

    private struct Question: View {
        let question: ForumQuestion
        @State private var expanded = false

        var body: some View {
            VStack(alignment: .leading, spacing: 8) {
                Text("Forum question").font(VaporFont.bold(14))
                VaporMarkdown(question.question)
                if let answer = question.answer {
                    Button(expanded ? "Hide answer" : "Read answer") { expanded.toggle() }
                    if expanded { VaporMarkdown(answer) }
                } else {
                    Text("Waiting for an answer").foregroundStyle(VaporTheme.inkMuted)
                }
            }
        }
    }
}
