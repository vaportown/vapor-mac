// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

struct SessionApprovalSubject: Codable, Hashable {
    let hostID: String
    let taskID: String
    let createdAtSecs: UInt64
    let sessionID: String

    enum CodingKeys: String, CodingKey {
        case hostID = "host_id", taskID = "task_id", createdAtSecs = "created_at_secs", sessionID = "session_id"
    }

    // The wrapper and its host compare identifiers byte for byte, including in replies.
    // spec[impl approval-request.policy.scoped]
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.createdAtSecs == rhs.createdAtSecs && SessionIdentity.same(lhs.hostID, rhs.hostID)
            && SessionIdentity.same(lhs.taskID, rhs.taskID) && SessionIdentity.same(lhs.sessionID, rhs.sessionID)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(createdAtSecs)
        hasher.combine(Data(hostID.utf8))
        hasher.combine(Data(taskID.utf8))
        hasher.combine(Data(sessionID.utf8))
    }
}

struct SessionApprovalMount: Hashable {
    static let feature = "local-session-vapor-approve-v1"
    let subject: SessionApprovalSubject
    let pid: UInt32
    var hostRevision: UInt64 = 0

    // spec[impl naming.compat.features]
    static func selected(task: TaskRecord, features: DaemonFeatures?, managed: Bool,
                         currentTasks: [TaskRecord], hostRevision: UInt64 = 0) -> Self? {
        guard managed, let features, features.features.contains(feature),
              let host = features.host, SessionIdentity.same(host, task.hostId), let wrapper = task.sessionId,
              [host, task.id, wrapper].allSatisfy(CompletionScope.identifier),
              let pid = task.pid, pid > 0, task.state.isActive, task.state != .launching,
              currentTasks.contains(where: { SessionIdentity.same($0.id, task.id)
                  && SessionIdentity.same($0.hostId, host) && SessionIdentity.same($0.sessionId, wrapper)
                  && $0.createdAtSecs == task.createdAtSecs && $0.pid == pid && $0.state.isActive && $0.state != .launching }) else { return nil }
        return Self(subject: .init(hostID: host, taskID: task.id, createdAtSecs: task.createdAtSecs, sessionID: wrapper),
                    pid: pid, hostRevision: hostRevision)
    }
}

struct SessionApprovalStatus: Decodable, Equatable {
    struct Limits: Decodable, Equatable {
        enum Permissions: String, Decodable { case auto, review, off }
        let permissions: Permissions
        let launchQuestions: Bool
        let transientRetries: Bool

        enum CodingKeys: String, CodingKey {
            case permissions, launchQuestions = "launch_questions", transientRetries = "transient_retries"
        }
    }

    let subject: SessionApprovalSubject
    let instance: String
    let revision: UInt32
    let enabled: Bool
    let applied: Bool
    let limits: Limits

    // A person may turn off a pending On before the wrapper acknowledges it.
    var mayToggle: Bool { applied || enabled }

    static func read(_ data: Data, for subject: SessionApprovalSubject) -> Self? {
        guard data.count <= 4096, let status = try? JSONDecoder().decode(Self.self, from: data),
              status.subject == subject, status.revision > 0, status.instance.utf8.count == 32,
              status.instance.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return status
    }
}

@MainActor @Observable
final class SessionApprovalModel {
    typealias Run = @MainActor (_ arguments: [String], _ input: Data, _ endpoint: DaemonEndpoint) async throws -> Data
    private struct Change: Encodable {
        let subject: SessionApprovalSubject
        let instance: String
        let seenRevision: UInt32
        let enabled: Bool
        enum CodingKeys: String, CodingKey { case subject, instance, seenRevision = "seen_revision", enabled }
    }

    private(set) var status: SessionApprovalStatus?
    private(set) var sending = false
    private(set) var uncertain = false
    private var witnessed: SessionApprovalStatus?
    private var generation = UUID()
    private var mount: SessionApprovalMount?
    private var latestRead: UUID?
    private let run: Run
    init(run: @escaping Run = CloudHostLinker.runInstalledCLI) { self.run = run }

    func attach(_ selected: SessionApprovalMount?) {
        generation = UUID()
        mount = selected
        status = nil
        witnessed = nil
        latestRead = nil
        sending = false
        uncertain = false
    }

    func read(while isCurrent: () -> Bool) async {
        guard let mount, !sending, latestRead == nil, isCurrent() else { return }
        let id = UUID()
        latestRead = id
        let data = try? await run(["sessions", "approve", "read", "--stdin"],
                                  JSONEncoder().encode(mount.subject), .defaultLocal)
        guard latestRead == id else { return }
        latestRead = nil
        guard isCurrent(), !Task.isCancelled else { return }
        let reply = data.flatMap { SessionApprovalStatus.read($0, for: mount.subject) }
        if let old = witnessed, let reply, reply.instance == old.instance,
           reply.revision < old.revision || (reply.revision == old.revision && reply.enabled != old.enabled) {
            status = nil
            return
        }
        status = reply
        if let reply { witnessed = reply; uncertain = false }
    }

    func change(_ enabled: Bool, from displayed: SessionApprovalStatus, while isCurrent: () -> Bool) async {
        // A read can finish while a tap waits for its task to run.
        guard let mount, status == displayed, witnessed == displayed, displayed.mayToggle,
              displayed.subject == mount.subject, enabled != displayed.enabled,
              !sending, isCurrent(), !Task.isCancelled else { return }
        let epoch = generation
        latestRead = nil
        sending = true
        uncertain = false
        let change = Change(subject: displayed.subject, instance: displayed.instance,
                            seenRevision: displayed.revision, enabled: enabled)
        let data = try? await run(["sessions", "approve", "set", "--stdin"], JSONEncoder().encode(change), .defaultLocal)
        guard epoch == generation else { return }
        sending = false
        guard isCurrent(), !Task.isCancelled else { status = nil; return }
        guard let data, let reply = SessionApprovalStatus.read(data, for: mount.subject),
              reply.instance == displayed.instance, reply.enabled == enabled, displayed.revision < .max,
              reply.revision == displayed.revision + 1 else {
            status = nil
            uncertain = true
            return
        }
        witnessed = reply
        status = reply
    }
}

struct SessionApprovalControl: View {
    let mount: SessionApprovalMount
    let decisions: [ApprovalRecord]
    let nowSecs: UInt64?
    let current: @MainActor () -> Bool
    @Environment(\.scenePhase) private var phase
    @State private var model: SessionApprovalModel
    @State private var showDecisions = false
    @State private var shownDecisions = 5
    @State private var changeTask: Task<Void, Never>?
    @State private var refresh = 0
    @State private var exhausted = false

    init(mount: SessionApprovalMount, decisions: [ApprovalRecord], nowSecs: UInt64? = nil,
         current: @escaping @MainActor () -> Bool, model: SessionApprovalModel = SessionApprovalModel()) {
        self.mount = mount
        self.decisions = decisions
        self.nowSecs = nowSecs
        self.current = current
        _model = State(initialValue: model)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let status = model.status, phase == .active {
                let enabled = Binding(get: { status.enabled }, set: { (enabled: Bool) in
                    guard phase == .active, current() else { return }
                    changeTask = Task { [status] in
                        await model.change(enabled, from: status, while: { phase == .active && current() })
                        refresh += 1
                    }
                })
                let unavailable = model.sending || !status.mayToggle
                Toggle(isOn: enabled) {
                    Text("Vapor Approve")
                        .font(VaporFont.regular(12))
                        .foregroundStyle(VaporTheme.ink)
                        .contentShape(Rectangle())
                        .onTapGesture { enabled.wrappedValue.toggle() }
                }
                .toggleStyle(VaporToggleStyle())
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityRepresentation {
                    Toggle("Vapor Approve", isOn: enabled)
                        .accessibilityIdentifier("vapor.session.approve")
                        .accessibilityHint(explanation(status))
                        .disabled(unavailable)
                }
                .disabled(unavailable)
                Text(explanation(status)).font(VaporFont.reading(11)).foregroundStyle(VaporTheme.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
                if !decisions.isEmpty {
                    Button(showDecisions ? "Hide recent decisions" : "Show recent decisions") {
                        shownDecisions = 5
                        showDecisions.toggle()
                    }
                    .buttonStyle(VaporActionButtonStyle(compact: true))
                    .accessibilityIdentifier("vapor.session.approve.decisions")
                    .accessibilityValue(showDecisions ? "Expanded" : "Collapsed")
                    if showDecisions {
                        ForEach(Array(decisions.prefix(shownDecisions)), id: \.approvalId) { decision in
                            let outcome = ApprovalPresentation.outcome(decision, nowSecs: nowSecs)
                            let summary = ApprovalPresentation.summaryLine(decision)
                            let event = ApprovalPresentation.closingEvent(decision)
                            let reason = ApprovalPresentation.lastReason(decision)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(outcome).font(VaporFont.regular(12))
                                Text(summary).font(VaporFont.regular(11))
                                    .foregroundStyle(VaporTheme.inkMuted)
                                    .fixedSize(horizontal: false, vertical: true)
                                if let event {
                                    Text(event).font(VaporFont.regular(11))
                                        .foregroundStyle(VaporTheme.inkMuted)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                if let reason {
                                    Text(reason).font(VaporFont.reading(11))
                                        .foregroundStyle(VaporTheme.inkMuted)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel([outcome, summary, event, reason].compactMap { $0 }.joined(separator: ". "))
                            .accessibilityIdentifier("vapor.session.approve.decision." + decision.approvalId)
                        }
                        if decisions.count > shownDecisions {
                            VaporPageFooter("More decisions", limit: $shownDecisions, step: 5)
                        }
                    }
                }
            } else if phase == .active && (model.uncertain || exhausted) {
                Text(model.uncertain ? "The host has not confirmed this change." : "Vapor Approve status is unavailable for this session.")
                    .font(VaporFont.reading(11))
                Button("Check status") { refresh += 1 }
                    .buttonStyle(VaporActionButtonStyle(compact: true))
                    .accessibilityIdentifier("vapor.session.approve.check")
            }
        }
        .onAppear { model.attach(mount) }
        .onDisappear { changeTask?.cancel(); model.attach(nil); showDecisions = false }
        .onChange(of: phase) { _, phase in
            changeTask?.cancel()
            model.attach(phase == .active ? mount : nil)
            showDecisions = false
        }
        .task(id: ReadKey(phase: phase, refresh: refresh)) {
            exhausted = false
            guard phase == .active else { return }
            var missing = 0
            while !Task.isCancelled, current() {
                await model.read(while: { phase == .active && current() })
                if model.status == nil { missing += 1 } else { missing = 0 }
                if missing >= 3 {
                    exhausted = true
                    return
                }
                let delay: Duration = model.status?.applied == true ? .seconds(15) : .seconds(1)
                do { try await Task.sleep(for: delay) } catch { return }
            }
        }
    }

    private struct ReadKey: Equatable { let phase: ScenePhase; let refresh: Int }

    // spec[impl ui.action.primary]
    func explanation(_ status: SessionApprovalStatus) -> String {
        if model.sending { return "Sending your setting to the host…" }
        if !status.applied {
            return status.enabled ? "On requested. Waiting for this session to turn Vapor Approve on."
                : "Off requested. Waiting for this session to turn Vapor Approve off."
        }
        if !status.enabled {
            return "Vapor pauses automatic retries and stops answering permission requests and launch questions. Your client keeps its own approval settings."
        }
        let permission: String = switch status.limits.permissions {
        case .auto: "Vapor can answer reviewed permissions."
        case .review: "Vapor reviews permissions and leaves the decision to you."
        case .off: "Vapor leaves permission requests to your client."
        }
        var details = [permission]
        if status.limits.launchQuestions { details.append("Known folder questions can be answered automatically.") }
        if status.limits.transientRetries { details.append("Verified interrupted turns can retry.") }
        return details.joined(separator: " ")
    }
}
