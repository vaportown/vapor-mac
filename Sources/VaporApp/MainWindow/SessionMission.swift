// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporMacCore

// A kept actor is distinct from both a session input address and a v1 Mission brief.
// spec[impl mission.keep.no-copy]
struct SessionMissionTarget: Hashable {
    static let feature = "local-session-keep-v1"
    let subject: SessionApprovalSubject
    let pid: UInt32
    let project: Data?
    let directory: Data
    let account: Data?
    let provider: ProviderKind

    static func selected(_ task: TaskRecord, host: String?, current: [TaskRecord]) -> Self? {
        guard let host, SessionIdentity.same(host, task.hostId), let wrapper = task.sessionId,
              [host, task.id, wrapper].allSatisfy(CompletionScope.identifier),
              let pid = task.pid, pid > 0, task.createdAtSecs > 0, task.state.isActive, task.state != .launching,
              task.facets["vapor.mission"] == nil else { return nil }
        let rows = current.filter { $0.hostIdentity == task.hostIdentity }
        guard rows.count == 1, let row = rows.first, row.pid == pid, row.createdAtSecs == task.createdAtSecs,
              row.state.isActive, row.state != .launching, row.facets["vapor.mission"] == nil,
              SessionIdentity.same(row.sessionId, wrapper), SessionIdentity.same(row.project, task.project),
              SessionIdentity.same(row.accountId, task.accountId), SessionIdentity.same(row.cwd, task.cwd),
              row.provider == task.provider else { return nil }
        let subject = SessionApprovalSubject(hostID: host, taskID: task.id, createdAtSecs: task.createdAtSecs, sessionID: wrapper)
        return Self(subject: subject, pid: pid, project: task.project.isEmpty ? nil : Data(task.project.utf8),
                    directory: Data(task.cwd.utf8), account: task.accountId.map { Data($0.utf8) }, provider: task.provider)
    }
}

@MainActor
struct SessionMission {
    typealias Run = @MainActor (_ host: String, _ arguments: [String], _ input: Data) async throws -> Data
    let target: SessionMissionTarget
    let run: Run

    struct Row: Decodable, Equatable {
        let id: String
        let title: String
        let project: String?
        let revision: UInt64
        let status: String
        let canPrompt: Bool
        let subject: SessionApprovalSubject?

        enum CodingKeys: String, CodingKey {
            case id, title, project, revision, status, subject, canPrompt = "can_prompt"
        }
    }

    private struct Page: Decodable {
        let host_id: String
        let missions: [Row]
        let next: String?
    }

    private struct Kept: Decodable {
        let mission: String
        let request_id: String
        let subject: SessionApprovalSubject
        let kept: Bool
    }

    private struct Accepted: Decodable {
        let mission: String
        let request_id: String
        let entry: String
        let state: String
    }

    enum Progress { case queued, waiting, started, stopped }
    private struct Receipt: Decodable {
        struct Effect: Decodable {
            let key: String
            let state: String
            let reason: String?
        }
        let entry: String
        let step: UInt64?
        let effect: Effect?
    }

    enum Failure: Error { case unavailable, changed }

    private static func actor(_ value: String) -> Bool {
        value.utf8.count == 28 && value.hasPrefix("m_") &&
            value.utf8.dropFirst(2).allSatisfy { "0123456789abcdefghjkmnpqrstvwxyz".utf8.contains($0) }
    }

    private func call<T: Decodable>(_ args: [String], _ input: Data = Data()) async throws -> T {
        let data = try await run(target.subject.hostID, ["mission"] + args, input)
        guard data.count <= 256 * 1024 else { throw Failure.unavailable }
        return try JSONDecoder().decode(T.self, from: data)
    }

    // Search by the exact live wrapper until the host confirms an actor.
    // Thereafter only that actor can supply its status, even with multiple children.
    func read(_ mission: String?, while current: () -> Bool) async throws -> Row? {
        var cursor: String?
        var match: Row?
        for _ in 0..<8 {
            guard current(), !Task.isCancelled else { throw Failure.changed }
            let page: Page = try await call(["kept"] + (cursor.map { ["--after", $0] } ?? []))
            guard current(), !Task.isCancelled, SessionIdentity.same(page.host_id, target.subject.hostID),
                  page.missions.count <= 32 else { throw Failure.changed }
            for row in page.missions {
                guard Self.actor(row.id), row.id > (cursor ?? ""), row.revision > 0 else { throw Failure.changed }
                cursor = row.id
                guard row.id == mission || row.subject == target.subject else { continue }
                guard match == nil, mission == nil || mission == row.id,
                      row.subject == nil || row.subject == target.subject,
                      row.project.map({ Data($0.utf8) }) == target.project else { throw Failure.changed }
                match = row
            }
            guard let next = page.next else {
                if mission != nil && match == nil { throw Failure.changed }
                return match
            }
            // Even a known actor cannot authorize a prompt if a later page
            // assigns this wrapper to another Mission during the same read.
            guard page.missions.count == 32, next == cursor else { throw Failure.changed }
        }
        throw Failure.unavailable
    }

    func keep(_ id: String) async throws -> String {
        struct Body: Encodable { let request_id: String; let subject: SessionApprovalSubject }
        let input = try JSONEncoder().encode(Body(request_id: id, subject: target.subject))
        let kept: Kept = try await call(["keep", "--json-stdin"], input)
        guard kept.kept, Self.actor(kept.mission), kept.request_id == id,
              kept.subject == target.subject else { throw Failure.changed }
        return kept.mission
    }

    static func valid(_ prompt: String) -> Bool {
        guard prompt.utf8.count <= 8192, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !prompt.utf8.contains(0) else { return false }
        // The host wraps the escaped prompt and its 32-digit child name in 16 KiB.
        let args = ["child": ["name": "work-" + String(repeating: "0", count: 32)], "prompt": ["text": prompt]]
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return ((try? encoder.encode(args).count) ?? Int.max) <= 16_384
    }

    // spec[impl mission.domain.prompt-into]
    struct Request {
        let id: String
        let row: Row
        let text: String
    }

    func submit(_ request: Request) async throws {
        struct Body: Encodable {
            let request_id: String
            let host_id: String
            let expected_revision: UInt64
            let prompt: String
        }
        let row = request.row
        let body = Body(request_id: request.id, host_id: target.subject.hostID,
                        expected_revision: row.revision, prompt: request.text)
        let result: Accepted = try await call(["prompt", row.id, "--json-stdin"], JSONEncoder().encode(body))
        guard result.mission == row.id, result.request_id == request.id,
              result.entry == "req/" + request.id, result.state == "queued" else { throw Failure.changed }
    }

    func check(_ mission: String, id: String) async throws -> Progress {
        let receipt: Receipt = try await call(["request", mission, id])
        if receipt.entry == "pending", receipt.effect == nil, receipt.step == nil { return .queued }
        if receipt.entry == "dropped", receipt.effect == nil { return .stopped }
        guard receipt.entry == "done", let step = receipt.step, step > 0, let effect = receipt.effect,
              let claim = UInt64(effect.key.dropFirst(3).prefix(while: { $0 != ":" })),
              effect.key == "fx=\(claim):\(step).0" else { throw Failure.unavailable }
        switch effect.state {
        case "ok": return .started
        case "failed": return .stopped
        case "planned": return effect.reason == "waiting_slot" ? .waiting : .queued
        case "started": return .queued
        default: throw Failure.unavailable
        }
    }
}
