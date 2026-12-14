// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// Shortcuts can select a saved action. They cannot supply instructions, fuel, or event data.
public enum MissionAutomationAction: String, Codable, Sendable {
    case wake, pause, resume

    public var title: String {
        switch self {
        case .wake: "Wake"
        case .pause: "Pause"
        case .resume: "Resume"
        }
    }

    fileprivate var command: MissionCommand.Action.Kind {
        switch self {
        case .wake: .wake
        case .pause: .pause
        case .resume: .resume
        }
    }
}

public enum MissionAutomationError: LocalizedError, Equatable {
    case unavailable, changed, busy, storage, unconfirmed

    public var errorDescription: String? {
        switch self {
        case .unavailable: "Open Vapor and check your sign-in and Mission permissions in Settings."
        case .changed: "The Mission changed. Review its brief and allow the action again in Settings."
        case .busy: "Check the Mission on its host. It may be busy, waiting for an answer, or within a minute of the last request."
        case .storage: "Vapor could not save the permission change. Check device storage and try again."
        case .unconfirmed: "Open Missions to check the last command before trying again."
        }
    }
}

public struct MissionAutomationGrant: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let host: String
    public let missionID: String
    public let action: MissionAutomationAction
    public let label: String
    public let issued: Date
    public let expires: Date
    public private(set) var lastRequested: Date?
    private let revision: UInt64
    private let brief: MissionBrief
    private let fundingPool: String?

    public init(mission: VaporMission, action: MissionAutomationAction, label: String, now: Date) throws {
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !mission.host.isEmpty, MissionWire.accepts(id: mission.id), mission.revision > 0,
              mission.status == (action == .resume ? .paused : .active),
              (1...48).contains(name.count), !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw MissionAutomationError.unavailable }
        self.id = UUID()
        self.host = mission.host
        self.missionID = mission.id
        self.action = action
        self.label = name
        self.issued = now
        self.expires = now.addingTimeInterval(30 * 86_400)
        self.revision = mission.revision
        self.brief = mission.brief
        self.fundingPool = mission.fundingPool
    }

    public func active(at now: Date) -> Bool {
        issued <= now && now < expires && (action != .resume || lastRequested == nil)
    }

    // spec[ref mission.revision.rises] spec[ref mission.mailbox.control-first]
    // Bind a resume to the exact pause that the person saw. A later pause wins.
    mutating func reserve(_ mission: VaporMission, at now: Date) throws -> MissionCommand {
        guard active(at: now) else { throw MissionAutomationError.unavailable }
        guard mission.host == host, mission.id == missionID, mission.revision >= revision,
              mission.brief == brief, mission.fundingPool == fundingPool,
              mission.status == (action == .resume ? .paused : .active),
              action != .resume || mission.revision == revision
        else { throw MissionAutomationError.changed }
        if let lastRequested, now.timeIntervalSince(lastRequested) < 60 { throw MissionAutomationError.busy }
        if action == .wake {
            guard !mission.pendingWake, mission.pendingEvent == nil, mission.activeRunId == nil,
                  mission.brief.wake.kind != .question else { throw MissionAutomationError.busy }
        }
        lastRequested = now
        return MissionCommand(missionId: missionID, host: host, expectedRevision: mission.revision, action: .init(action.command))
    }
}

#if canImport(CryptoKit)
/// Use the same per-pairing encryption as confirmed views, in a separate backup-excluded folder.
/// Serialize read-modify-write with permission changes, including the final check after network I/O.
@MainActor
public struct MissionAutomationStore {
    private let cache: PairedDeviceCache
    private let name = "permissions"

    public init(mode: RelayConnectionMode, root: URL? = nil) throws {
        guard let root = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              let cache = PairedDeviceCache(mode: mode, directory: root.appendingPathComponent("Vapor/MissionAutomations"),
                                            domain: "town.vapor.mission-automations.v1")
        else { throw MissionAutomationError.unavailable }
        self.cache = cache
    }

    public func list(at now: Date) throws -> [MissionAutomationGrant] {
        let grants = try cache.read([MissionAutomationGrant].self, name: name) ?? []
        return grants.filter { $0.active(at: now) }
    }

    public func allow(_ grant: MissionAutomationGrant, at now: Date) throws {
        var grants = try list(at: now)
        guard grant.active(at: now), grants.count < 32, !grants.contains(where: {
            $0.label.localizedCaseInsensitiveCompare(grant.label) == .orderedSame ||
                ($0.host == grant.host && $0.missionID == grant.missionID && $0.action == grant.action)
        }) else { throw MissionAutomationError.unavailable }
        grants.append(grant)
        try cache.write(grants, name: name, excludeFromBackup: true)
    }

    public func revoke(_ id: UUID, at now: Date) throws {
        let kept = try list(at: now).filter { $0.id != id }
        try cache.write(kept, name: name, excludeFromBackup: true)
    }

    public func isReserved(_ id: UUID, requested: Date, now: Date) throws -> Bool {
        let grants = try cache.read([MissionAutomationGrant].self, name: name) ?? []
        return grants.contains { $0.id == id && $0.lastRequested == requested && requested <= now && now < $0.expires }
    }

    public func revokeAll() throws { try cache.remove(name) }

    /// Commit the cooldown before dispatch. A crash or lost reply cannot undo it.
    public func reserve(id: UUID, mission: VaporMission, at now: Date) throws -> MissionCommand {
        var grants = try list(at: now)
        guard let i = grants.firstIndex(where: { $0.id == id }) else { throw MissionAutomationError.unavailable }
        let command = try grants[i].reserve(mission, at: now)
        try cache.write(grants, name: name, excludeFromBackup: true)
        return command
    }
}
#endif
