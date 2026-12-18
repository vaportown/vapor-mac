// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporMacCore

/// The read row and a five-minute input grant have independent reviews and lifetimes.
@MainActor
struct SessionPhoneAccess {
    enum Problem: Error { case changed, unavailable }
    enum Action: String, Codable, CaseIterable {
        case reply, queue, steer
        var label: String {
            switch self {
            case .reply: "Reply when idle"
            case .queue: "Queue a follow-up"
            case .steer: "Steer a live turn"
            }
        }
    }

    struct Link: Decodable, Equatable {
        let device_id, view_id, row_id: String
        let has_other_rows: Bool
        func matches(_ value: PairedInputLocator) -> Bool {
            device_id == value.device_id && view_id == value.view_id && row_id == value.row_id
        }
    }
    struct Grant: Equatable {
        let locator: PairedInputLocator
        let actions: [Action]
        let expires: Date
        let approved: Bool
    }
    struct Selection {
        let views: [Link]
        let current: Grant?
        let selected: Link?
        let actions: [Action]
    }
    struct Preview {
        let phone: QuestionPhone
        let link: Link
        let receipt: String
        let name: String
        let status: String
    }
    enum Command {
        case selection, prepare, approve, revoke, create, preview, admit, forget, discard
        var args: [String] {
            let command: [String] = switch self {
            case .selection: ["paired", "selection"]
            case .prepare: ["paired", "prepare"]
            case .approve: ["paired", "approve"]
            case .revoke: ["paired", "revoke"]
            case .create: ["view", "create-paired"]
            case .preview: ["view", "prepare"]
            case .admit: ["view", "admit"]
            case .forget: ["view", "forget"]
            case .discard: ["view", "revoke"]
            }
            return ["sessions", "input"] + command + ["--stdin"]
        }
    }

    let subject: SessionApprovalSubject
    let project: String
    let title: String
    let current: @MainActor () -> Bool
    let phones: @MainActor () async throws -> [QuestionPhone]
    let run: @MainActor (Command, Data) async throws -> Data

    var retireOnLastRemoval: @MainActor () -> Bool = { false }
    var present: @MainActor (Grant) -> Void = { _ in }
    var withdraw: @MainActor (Grant) -> Void = { _ in }

    static func local(_ store: PoolStore, _ task: TaskRecord, _ mount: SessionApprovalMount,
                      visible: @escaping @MainActor () -> Bool) -> Self? {
        guard store.usesManagedHostEndpoint, !store.hasDaemonURLEnvOverride,
              store.daemonFeatures?.features.contains("paired-session-input-v1") == true else { return nil }
        let visit = store.connectionGeneration
        let host = mount.subject.hostID
        let valid: @MainActor () -> Bool = { [weak store] in
            guard let store, !Task.isCancelled, visible(), store.connectionGeneration == visit,
                  store.inputMount(task) == mount, store.usesManagedHostEndpoint,
                  !store.hasDaemonURLEnvOverride else { return false }
            return store.daemonFeatures?.features.contains("paired-session-input-v1") == true
        }
        let label = task.title.trimmingCharacters(in: .whitespacesAndNewlines)
        var service = Self(subject: mount.subject, project: task.project,
                    title: label.isEmpty || label.utf16.count > 96 ? "Session" : label,
                    current: valid, phones: { [weak store] in
            guard valid(), let store, let token = store.cloudToken, !token.isEmpty else { return [] }
            try CloudHostLinker.requirePerson()
            let result = try await store.client.sessionInputPhones(token: token, host: host)
            guard valid() else { throw Problem.changed }
            return result
        }, run: { command, data in
            try CloudHostLinker.requirePerson()
            return try await CloudHostLinker.runInstalledCLI(arguments: command.args, input: data, endpoint: .defaultLocal)
        })
        service.retireOnLastRemoval = { [weak store] in
            store?.daemonFeatures?.features.contains("sessions-paired-while-shared-v1") == true
        }
        service.present = { [weak store] grant in
            guard grant.approved, valid(), let store,
                  let row = SharedChapterScope(task)?.resolve(in: store.state),
                  store.inputMount(row) == mount else { return }
            store.chapterAccess?.showInput(grant.locator, for: row, until: grant.expires)
        }
        service.withdraw = { [weak store] grant in
            store?.chapterAccess?.hideInput(grant.locator)
        }
        return service
    }

    private typealias JSON = [String: Any]
    private func invoke(_ op: Command, _ payload: JSON) async throws -> JSON {
        guard current() else { throw Problem.changed }
        let data = try await run(op, JSONSerialization.data(withJSONObject: payload))
        let valid = op == .selection ? PortableViewJSON.acceptsLocalSessionSelection(data)
            : PortableViewJSON.accepts(data, unsignedIntegersOnly: true)
        guard current(), valid,
              let json = try JSONSerialization.jsonObject(with: data) as? JSON else { throw Problem.changed }
        return json
    }

    private func mutate(_ op: Command, _ payload: JSON) async throws {
        struct Result: Decodable { let applied: Bool }
        let json = try await invoke(op, payload)
        guard try decode(Result.self, json).applied else { throw Problem.unavailable }
    }

    private func decode<T: Decodable>(_ type: T.Type, _ value: Any) throws -> T {
        try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: value))
    }

    private var identity: JSON {
        ["host_id": subject.hostID, "task_id": subject.taskID, "session_id": subject.sessionID,
         "created_at_secs": subject.createdAtSecs]
    }

    private func id(_ value: String, _ prefix: String) -> Bool {
        value.utf8.count == 34 && value.hasPrefix(prefix) &&
            value.utf8.dropFirst(2).allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private func grant(_ json: JSON, pending: Bool = false) throws -> Grant {
        struct Body: Decodable { let actions: [Action]; let expires_at: UInt64; let approved: Bool? }
        let body = try decode(Body.self, json)
        guard let loc = json["locator"] as? JSON, !body.actions.isEmpty,
              Set(body.actions).count == body.actions.count,
              pending ? json["approved"] == nil : body.approved != nil else { throw Problem.changed }
        let locator = try PairedInputLocator(JSONSerialization.data(withJSONObject: loc))
        guard SessionIdentity.same(locator.host_id, subject.hostID) else { throw Problem.changed }
        return Grant(locator: locator, actions: body.actions, expires: Date(timeIntervalSince1970: Double(body.expires_at)),
                     approved: body.approved == true)
    }

    func selection(_ device: String? = nil) async throws -> Selection {
        struct Body: Decodable {
            let actions: [Action]
            let views: [Link]
            let view_id, row_id: String?
        }
        var request: JSON = ["subject": identity]
        if let device { request["device_id"] = device }
        let json = try await invoke(.selection, request)
        let body = try decode(Body.self, json)
        let links = body.views
        guard links.count <= 1024, links.allSatisfy({ id($0.view_id, "g-") && id($0.row_id, "r-") }),
              Set(links.map(\.row_id)).count == links.count,
              Set(body.actions).count == body.actions.count else { throw Problem.changed }
        let selected = links.first { $0.device_id == device && $0.view_id == body.view_id && $0.row_id == body.row_id }
        if selected == nil && (body.view_id != nil || body.row_id != nil || !body.actions.isEmpty) { throw Problem.changed }
        let active = try (json["current"] as? JSON).map { try grant($0) }
        if json["current"] != nil && active == nil { throw Problem.changed }
        return Selection(views: links, current: active, selected: selected, actions: body.actions)
    }

    func preview(_ phone: QuestionPhone) async throws -> Preview {
        guard !project.isEmpty, try await phones().contains(phone) else { throw Problem.changed }
        let selection = try await selection(phone.id)
        guard !selection.views.contains(where: { $0.device_id == phone.id }) else { throw Problem.changed }
        let host = subject.hostID
        let request: JSON = ["host_id": host, "device_id": phone.id, "project": project, "instance_id": "sessions"]
        // Only the host can atomically decide when the final row and pending review are gone.
        // Never repeat an uncertain creation with a different lifetime.
        let new = try await invoke(.create, retireOnLastRemoval() ? ["while_shared": request] : request)
        guard new["host_id"] as? String == host, new["issuer"] as? String == "https://vapor.town",
              new["audience"] as? String == "vapor.sessions.paired.v1",
              let view = new["grant_id"] as? String, id(view, "g-") else { throw Problem.changed }
        do {
            let reply = try await invoke(.preview, ["host_id": host, "grant_id": view,
                                                    "task_id": subject.taskID, "name": title, "mode": "live"])
            guard let receipt = reply["receipt"] as? String, id(receipt, "p-"), let row = reply["row"] as? JSON,
                  row["mode"] as? String == "live", let name = row["name"] as? String,
                  SessionIdentity.same(name, title), row["project"] == nil || row["project"] is NSNull,
                  let status = row["status"] as? String, ["working", "waiting", "idle"].contains(status),
                  let rowID = row["id"] as? String, id(rowID, "r-") else { throw Problem.changed }
            return Preview(phone: phone, link: Link(device_id: phone.id, view_id: view, row_id: rowID, has_other_rows: false),
                           receipt: receipt, name: name, status: status)
        } catch {
            try? await mutate(.discard, ["host_id": host, "grant_id": view])
            throw error
        }
    }

    func discard(_ preview: Preview) async throws {
        try await mutate(.discard, ["host_id": subject.hostID, "grant_id": preview.link.view_id])
    }

    func admit(_ preview: Preview) async throws {
        guard try await phones().contains(preview.phone) else { throw Problem.changed }
        try await mutate(.admit, ["host_id": subject.hostID, "grant_id": preview.link.view_id,
                                  "receipt": preview.receipt])
    }

    func prepare(_ phone: QuestionPhone, link: Link, actions: [Action]) async throws -> Grant {
        guard !actions.isEmpty, Set(actions).count == actions.count, try await phones().contains(phone) else { throw Problem.changed }
        let live = try await selection(phone.id)
        guard live.selected == link, live.current == nil,
              actions.allSatisfy(live.actions.contains) else { throw Problem.changed }
        let json = try await invoke(.prepare, ["subject": identity, "device_id": phone.id,
                                               "view_id": link.view_id, "row_id": link.row_id,
                                               "actions": actions.map(\.rawValue)])
        let draft = try grant(json, pending: true)
        guard link.matches(draft.locator), draft.actions == actions,
              draft.expires > Date(), draft.expires.timeIntervalSinceNow <= 301 else { throw Problem.changed }
        return draft
    }

    func approve(_ draft: Grant, phone: QuestionPhone) async throws -> Grant {
        guard !draft.approved, phone.id == draft.locator.device_id, try await phones().contains(phone) else { throw Problem.changed }
        let live = try await selection(phone.id)
        guard live.current == draft, live.selected?.matches(draft.locator) == true,
              draft.actions.allSatisfy(live.actions.contains), draft.expires > Date() else { throw Problem.changed }
        try await mutate(.approve, try payload(draft))
        let active = try await selection(phone.id)
        guard let approved = active.current, approved.approved, active.selected?.matches(approved.locator) == true,
              approved.locator == draft.locator, approved.actions == draft.actions,
              approved.expires == draft.expires, approved.expires > Date() else { throw Problem.changed }
        return approved
    }

    private func payload(_ grant: Grant) throws -> JSON {
        guard let value = try JSONSerialization.jsonObject(with: grant.locator.json) as? JSON,
              SessionIdentity.same(grant.locator.host_id, subject.hostID) else { throw Problem.changed }
        return value
    }

    func revoke(_ grant: Grant) async throws {
        withdraw(grant)
        try await mutate(.revoke, try payload(grant))
    }

    func forget(_ link: Link) async throws {
        let live = try await selection()
        guard live.views.contains(link) else { throw Problem.changed }
        if let active = live.current, link.matches(active.locator) { try await revoke(active) }
        try await mutate(.forget, ["host_id": subject.hostID, "grant_id": link.view_id, "row_id": link.row_id])
    }
}
