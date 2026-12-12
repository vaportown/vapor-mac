// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppIntents
import Foundation
import Observation
import VaporMacCore

@MainActor
@Observable
final class IOSMissionAutomations {
    static let shared = IOSMissionAutomations()
    private init() {}

    private var revision = 0
    private var pending: Set<UUID> = []

    private var pairing: RelayConnectionMode? {
        guard !IOSReviewedSessions.isSelected else { return nil }
        #if DEBUG
        guard ProcessInfo.processInfo.environment["VAPOR_IOS_PREVIEW_SCENARIO"] == nil else { return nil }
        #endif
        let policy = CompanionUpdatePolicy(minSupported: UserDefaults.standard.string(forKey: IOSPoolStore.minSupportedKey))
        guard !policy.requiresUpdate(current: VaporMacVersion.current), let token = KeychainTokenStore().load() else { return nil }
        return .cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: token)
    }

    var shareDestination: String? {
        guard let pairing else { return nil }
        return CurrentPromptDraft(paired: pairing).shareDestination
    }

    var available: [MissionAutomationGrant] {
        _ = revision
        guard let pairing else { return [] }
        return (try? MissionAutomationStore(mode: pairing).list(at: Date())) ?? []
    }

    var activeIDs: Set<UUID>? {
        guard let pairing, let grants = try? MissionAutomationStore(mode: pairing).list(at: Date()) else { return nil }
        return Set(grants.map(\.id))
    }

    func allow(_ grant: MissionAutomationGrant, for mode: RelayConnectionMode) throws {
        guard mode == pairing else { throw MissionAutomationError.unavailable }
        try MissionAutomationStore(mode: mode).allow(grant, at: Date())
        revision += 1
    }

    func revoke(_ id: UUID) throws {
        guard let pairing else { throw MissionAutomationError.unavailable }
        try MissionAutomationStore(mode: pairing).revoke(id, at: Date())
        IOSPlaceMonitor.shared.remove(id)
        revision += 1
    }

    func revokeAll() {
        if let pairing { try? MissionAutomationStore(mode: pairing).revokeAll() }
        revision += 1
    }

    func perform(id: UUID) async throws {
        guard let mode = pairing, let grant = available.first(where: { $0.id == id }) else {
            throw MissionAutomationError.unavailable
        }
        guard pending.insert(id).inserted else { throw MissionAutomationError.busy }
        defer { pending.remove(id) }
        let client = VaporClient(mode: mode)
        let mission: VaporMission
        do { mission = try await client.mission(host: grant.host, id: grant.missionID) }
        catch { throw MissionAutomationError.unavailable }

        let journal = MissionCommandJournal.shared
        let store = try MissionAutomationStore(mode: mode)
        do {
            guard try await journal.pending(mode, host: grant.host) == nil else { throw MissionAutomationError.unconfirmed }
        } catch { throw MissionAutomationError.unconfirmed }
        guard pairing == mode, !Task.isCancelled else { throw MissionAutomationError.unavailable }
        let requested = Date()
        let command = try store.reserve(id: id, mission: mission, at: requested)
        if grant.action == .resume { IOSPlaceMonitor.shared.remove(id) }
        revision += 1
        do { try await journal.reserve(command, mode: mode) }
        catch { throw MissionAutomationError.unconfirmed }

        // Sign-out or revocation while we waited for the journal cancels the request.
        guard pairing == mode, !Task.isCancelled, (try? store.isReserved(id, requested: requested, now: Date())) == true else {
            try? await journal.resolve(command, mode: mode)
            throw MissionAutomationError.unavailable
        }
        do {
            _ = try await client.sendMission(command)
            try await journal.resolve(command, mode: mode)
        } catch VaporClientError.httpError(let status, _) where [400, 409, 422].contains(status) {
            try? await journal.resolve(command, mode: mode)
            throw MissionAutomationError.changed
        } catch {
            // Keep the exact command for the owner to reconcile in Missions. Never retry by guessing.
            throw MissionAutomationError.unconfirmed
        }
    }
}

/// Only a person's chosen shortcut label and an opaque local ID reach Shortcuts.
struct ApprovedMissionAction: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Approved Mission action")
    static let defaultQuery = ApprovedMissionQuery()
    let id: String
    let label: String

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(label)") }
}

struct ApprovedMissionQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [ApprovedMissionAction] {
        let actions = try await suggestedEntities()
        return identifiers.compactMap { id in actions.first(where: { $0.id == id }) }
    }

    func suggestedEntities() async throws -> [ApprovedMissionAction] {
        await IOSMissionAutomations.shared.available.map {
            ApprovedMissionAction(id: $0.id.uuidString, label: "\($0.action.title) · \($0.label)")
        }
    }
}

struct PerformMissionActionIntent: AppIntent {
    static let title: LocalizedStringResource = "Request a Mission action"
    static let description = IntentDescription("Allow a wake, pause, or resume in Vapor Settings. Choose a briefing Mission to request a briefing.")
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication

    @Parameter(title: "Approved action") var action: ApprovedMissionAction

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let id = UUID(uuidString: action.id) else { throw MissionAutomationError.unavailable }
        try await IOSMissionAutomations.shared.perform(id: id)
        return .result(dialog: "The host accepted the Mission command.")
    }
}

/// A Shortcut may prepare a selection. Only the person can add it to a draft and send it.
struct StagePhoneContextIntent: AppIntent {
    static let title: LocalizedStringResource = "Prepare context for Vapor"
    static let description = IntentDescription("Save a short text file on this phone for review in New session. Nothing goes to a host until you confirm dispatch.")
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    @Parameter(title: "Context") var context: String

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let destination = IOSMissionAutomations.shared.shareDestination,
              let inbox = PromptShareInbox.device else { throw MissionAutomationError.unavailable }
        try inbox.stageContext(context, for: destination)
        return .result(dialog: "Open New session in Vapor to review the file and choose a host.")
    }
}
