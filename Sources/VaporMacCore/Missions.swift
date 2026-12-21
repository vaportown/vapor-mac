// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

public enum MissionWork: String, Codable, CaseIterable, Sendable {
    case taste, complex, routine
}

public enum MissionWakeKind: String, Codable, CaseIterable, Sendable {
    case manual, at, interval, question, event
}

public struct MissionWake: Codable, Equatable, Sendable {
    public var kind: MissionWakeKind
    public var atSecs: UInt64?
    public var everySecs: UInt64?
    public var nextAtSecs: UInt64?
    public var questionId: String?
    public var key: String?

    public init(_ kind: MissionWakeKind, atSecs: UInt64? = nil, everySecs: UInt64? = nil,
                nextAtSecs: UInt64? = nil, questionId: String? = nil, key: String? = nil) {
        self.kind = kind
        self.atSecs = atSecs
        self.everySecs = everySecs
        self.nextAtSecs = nextAtSecs
        self.questionId = questionId
        self.key = key
    }
}

public struct MissionSpareCapacity: Codable, Equatable, Sendable {
    public var interactiveReserveMicrofuel: Int64
    public var withinSecs: UInt64
    public init(interactiveReserveMicrofuel: Int64, withinSecs: UInt64) {
        self.interactiveReserveMicrofuel = interactiveReserveMicrofuel
        self.withinSecs = withinSecs
    }
}

public struct MissionEvent: Codable, Equatable, Sendable {
    public let key: String
    public let eventId: String
}

public struct MissionBrief: Codable, Equatable, Sendable {
    public var title: String
    public var project: String
    public var cwd: String
    public var instructions: String
    public var sourceTaskId: String?
    public var spareCapacity: MissionSpareCapacity?
    public var workClass: MissionWork
    public var dailyMicrofuel: Int64
    public var capacityMicrofuel: Int64
    public var estimateMicrofuel: Int64
    public var wake: MissionWake

    public init(title: String, project: String, cwd: String, instructions: String, workClass: MissionWork,
                dailyMicrofuel: Int64, capacityMicrofuel: Int64, estimateMicrofuel: Int64, wake: MissionWake, sourceTaskId: String? = nil, spareCapacity: MissionSpareCapacity? = nil) {
        self.title = title
        self.project = project
        self.cwd = cwd
        self.instructions = instructions
        self.sourceTaskId = sourceTaskId
        self.spareCapacity = spareCapacity
        self.workClass = workClass
        self.dailyMicrofuel = dailyMicrofuel
        self.capacityMicrofuel = capacityMicrofuel
        self.estimateMicrofuel = estimateMicrofuel
        self.wake = wake
    }
}

public enum MissionFuel {
    /// Decimal input in Trail fuel units with up to six fractional digits. Arithmetic stays exact.
    public static func parse(_ text: String) -> Int64? {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), !parts[0].isEmpty, parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        let fraction = parts.count == 2 ? String(parts[1]) : ""
        guard fraction.count <= 6 else { return nil }
        return Int64(String(parts[0]) + fraction + String(repeating: "0", count: 6 - fraction.count))
    }

    public static func format(_ value: Int64) -> String {
        let units = value.magnitude
        var fraction = String(format: "%06u", UInt32(units % 1_000_000))
        while fraction.last == "0" { fraction.removeLast() }
        let prefix = value < 0 ? "-" : ""
        return prefix + String(units / 1_000_000) + (fraction.isEmpty ? "" : "." + fraction)
    }
}

public struct MissionFuelPool: Decodable, Equatable, Sendable {
    public let id: String
    public let host: String
    public let revision: UInt64
    public let dailyMicrofuel: Int64
    public let weights: [String: UInt32]
}

public struct MissionGoal: Codable, Equatable, Sendable {
    public let title: String
    public let done: Bool
    public let workClass: MissionWork?
}

public enum MissionStatus: String, Codable, Sendable { case active, paused, ended }

public struct VaporMission: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let host: String
    public let revision: UInt64
    public let status: MissionStatus
    public let brief: MissionBrief
    public let fundingPool: String?
    public let balanceMicrofuel: Int64
    public let goals: [MissionGoal]
    public let lastResult: String?
    public private(set) var lastSummary: String?
    public let activeRunId: String?
    public let pendingWake: Bool
    public let nextWorkClass: MissionWork?
    public let pendingEvent: MissionEvent?

    // Derived text is local and transient. Keep it out of re-encoded records.
    private enum CodingKeys: String, CodingKey {
        case id, host, revision, status, brief, fundingPool, balanceMicrofuel, goals
        case lastResult, activeRunId, pendingWake, nextWorkClass, pendingEvent
    }
}

// spec[impl summary.mission.replies]
extension VaporMission {
    fileprivate static let localSummaryKey = CodingUserInfoKey(rawValue: "town.vapor.local-mission-summary")!

    /// Most results arrive without padding. Comparing a short summary with
    /// one of those results only needs the byte count and two edge scalars.
    private static func isShorter(_ summary: String, than result: String) -> Bool {
        let bytes = summary.utf8.count
        let spaces = CharacterSet.whitespacesAndNewlines
        guard result.utf8.count > bytes else { return false }
        if let start = result.unicodeScalars.first, let end = result.unicodeScalars.last,
           !spaces.contains(start), !spaces.contains(end) { return true }
        return result.trimmingCharacters(in: spaces).utf8.count > bytes
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        host = try values.decode(String.self, forKey: .host)
        revision = try values.decode(UInt64.self, forKey: .revision)
        status = try values.decode(MissionStatus.self, forKey: .status)
        brief = try values.decode(MissionBrief.self, forKey: .brief)
        fundingPool = try values.decodeIfPresent(String.self, forKey: .fundingPool)
        balanceMicrofuel = try values.decode(Int64.self, forKey: .balanceMicrofuel)
        goals = try values.decode([MissionGoal].self, forKey: .goals)
        lastResult = try values.decodeIfPresent(String.self, forKey: .lastResult)
        activeRunId = try values.decodeIfPresent(String.self, forKey: .activeRunId)
        pendingWake = try values.decode(Bool.self, forKey: .pendingWake)
        nextWorkClass = try values.decodeIfPresent(MissionWork.self, forKey: .nextWorkClass)
        pendingEvent = try values.decodeIfPresent(MissionEvent.self, forKey: .pendingEvent)

        enum Derived: String, CodingKey { case lastSummary }
        guard decoder.userInfo[Self.localSummaryKey] as? Bool == true, let lastResult,
              let raw = try? decoder.container(keyedBy: Derived.self).decode(String.self, forKey: .lastSummary)
        else { return }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 512,
              Self.isShorter(text, than: lastResult),
              !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control || $0 == "\u{2028}" || $0 == "\u{2029}" }),
              SessionChapters.isGenerated(text) else { return }
        lastSummary = text
    }
}

public struct MissionCommand: Codable, Equatable, Sendable {
    public struct Action: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, Sendable {
            case create, edit, pause, resume, end, wake, grant, signal
            case disableSpareCapacity = "disable_spare_capacity"
        }
        public let kind: Kind
        public let brief: MissionBrief?
        public let microfuel: Int64?
        public let key: String?
        public let eventId: String?

        public init(_ kind: Kind, brief: MissionBrief? = nil, microfuel: Int64? = nil, key: String? = nil, eventId: String? = nil) {
            self.kind = kind
            self.brief = brief
            self.microfuel = microfuel
            self.key = key
            self.eventId = eventId
        }
    }

    public let requestId: String
    public let missionId: String
    public let host: String
    public let expectedRevision: UInt64
    public let action: Action

    public init(missionId: String, host: String, expectedRevision: UInt64, action: Action) {
        self.requestId = UUID().uuidString
        self.missionId = missionId
        self.host = host
        self.expectedRevision = expectedRevision
        self.action = action
    }
}

public struct MissionPass: Decodable, Identifiable, Equatable, Sendable {
    public struct Checkpoint: Decodable, Equatable, Sendable {
        public let result: String
        public let nextWake: MissionWake

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.nextWake == rhs.nextWake && SessionIdentity.same(lhs.nextWake.questionId, rhs.nextWake.questionId)
                && SessionIdentity.same(lhs.nextWake.key, rhs.nextWake.key) && SessionIdentity.same(lhs.result, rhs.result)
        }
    }
    public struct Route: Decodable, Equatable, Sendable {
        public let provider: String
        public let requestedModel: String
        public let requestedEffort: String
        public let observedModel: String?
    }
    public let id: String
    public let missionId: String
    public let project: String?
    public let workClass: MissionWork?
    public let startedAtSecs: UInt64
    public let state: String?
    public let retryAtSecs: UInt64?
    public let reservedMicrofuel: Int64
    public let launchClaimed: Bool
    /// Only true records a request. The session may still be running, and
    /// the host reports checkpoints and settlement independently.
    public let fuelStopRequested: Bool?
    public let estimatedSettlement: Bool
    public let actualMicrofuel: Int64?
    public let priceBasis: String?
    public var measuredMicrofuel: Int64? {
        guard let actualMicrofuel, actualMicrofuel >= 0, !estimatedSettlement else { return nil }
        return actualMicrofuel
    }
    public let checkpoint: Checkpoint?
    public let routes: [Route]

    // The reader can reuse a pass only if it would still show the same
    // information and open the same links and Forum question.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.missionId == rhs.missionId && SessionIdentity.same(lhs.project, rhs.project)
            && lhs.workClass == rhs.workClass && lhs.startedAtSecs == rhs.startedAtSecs
            && lhs.state == rhs.state && lhs.retryAtSecs == rhs.retryAtSecs
            && lhs.reservedMicrofuel == rhs.reservedMicrofuel && lhs.launchClaimed == rhs.launchClaimed
            && lhs.fuelStopRequested == rhs.fuelStopRequested
            && lhs.estimatedSettlement == rhs.estimatedSettlement && lhs.actualMicrofuel == rhs.actualMicrofuel
            && lhs.priceBasis == rhs.priceBasis && lhs.checkpoint == rhs.checkpoint && lhs.routes == rhs.routes
    }
}

/// The measured passes on the most recent history page. An older page is compared
/// with the same recent observations, so browsing does not change the reference group.
public struct RecentPassFuel: Sendable {
    private let measuredByBasis: [String: [String: Int64]]

    public init(_ recentPasses: [MissionPass] = []) {
        var amounts: [String: [String: Int64]] = [:]
        for pass in recentPasses {
            if let amount = pass.measuredMicrofuel, let basis = pass.priceBasis, !basis.isEmpty {
                amounts[basis, default: [:]][pass.id] = amount
            }
        }
        measuredByBasis = amounts
    }

    public func comparison(for pass: MissionPass) -> (percentile: Double?, count: Int) {
        guard let basis = pass.priceBasis, let measured = measuredByBasis[basis] else { return (nil, 0) }
        let peers = measured.filter { $0.key != pass.id }.values
        guard let amount = pass.measuredMicrofuel, peers.count >= 5 else {
            return (nil, peers.count)
        }
        let lower = peers.count { $0 < amount }
        let equal = peers.count { $0 == amount }
        return ((Double(lower) + Double(equal) / 2) / Double(peers.count), peers.count)
    }
}

private struct MissionContinuation: Decodable, Sendable {
    let explicit: Bool
    let value: String?

    private enum Key: String, CodingKey { case nextCursor }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Key.self)
        explicit = fields.contains(.nextCursor)
        value = try fields.decodeIfPresent(String.self, forKey: .nextCursor)
    }

    func next(ids: [String], limit: Int) throws -> String? {
        if explicit {
            if let value, ids.last != value { throw VaporClientError.invalidResponse }
            return value
        }
        return ids.count == limit ? ids.last : nil
    }
}

public struct MissionPage: Decodable, Sendable {
    public let host: String
    public let missions: [VaporMission]
    fileprivate let continuation: MissionContinuation
    public fileprivate(set) var nextCursor: String?

    private enum Key: String, CodingKey { case host, missions }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Key.self)
        host = try fields.decode(String.self, forKey: .host)
        missions = try fields.decode([VaporMission].self, forKey: .missions)
        continuation = try MissionContinuation(from: decoder)
        nextCursor = continuation.value
    }
}

public struct MissionPassPage: Decodable, Sendable {
    public let host: String
    public let passes: [MissionPass]
    fileprivate let continuation: MissionContinuation
    public fileprivate(set) var nextCursor: String?

    private enum Key: String, CodingKey { case host, passes }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Key.self)
        host = try fields.decode(String.self, forKey: .host)
        passes = try fields.decode([MissionPass].self, forKey: .passes)
        continuation = try MissionContinuation(from: decoder)
        nextCursor = continuation.value
    }
}

public struct MissionRoute: Decodable, Sendable {
    public let family: String
    public let model: String
    public let effort: String
    public let provider: String
    public let accountId: String
}

public struct MissionRoutePreview: Decodable, Sendable {
    public let host: String
    public let routes: [MissionRoute]
    public let reason: String?
}

public struct MissionRoutePreferences: Codable, Equatable, Sendable {
    public let version: Int
    public var taste: [String]
    public var complex: [String]
    public var routine: [String]
}

public enum MissionWire {
    public static let pageSize = 20

    public static func encode(_ command: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(command)
    }

    public static func decode<T: Decodable>(_ type: T.Type, from data: Data, localSummaries: Bool = false) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.userInfo[VaporMission.localSummaryKey] = localSummaries
        return try decoder.decode(type, from: data)
    }

    public static func accepts(id: String) -> Bool {
        (1...128).contains(id.utf8.count) && id != "commands" && id != "runs" && id.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    public static func validate(_ page: MissionPage, host: String?, after: String?, limit: Int = pageSize) throws {
        let ids = page.missions.map(\.id)
        guard !page.host.isEmpty, host == nil || SessionIdentity.same(page.host, host), ids.count <= limit,
              Set(ids).count == ids.count, ids == ids.sorted(), ids.allSatisfy(accepts),
              after.map({ cursor in ids.allSatisfy { $0 > cursor } }) ?? true,
              page.missions.allSatisfy({ SessionIdentity.same($0.host, page.host) }) else { throw VaporClientError.invalidResponse }
    }
}

#if os(macOS) || os(iOS)
extension VaporClient {
    private func missionData(_ path: String, host: String?, query: [URLQueryItem] = [], body: Data? = nil) async throws -> Data {
        guard !mode.isCloudRelay || host?.isEmpty == false else { throw VaporClientError.invalidURL }
        let target = host.map { [URLQueryItem(name: "host_id", value: $0)] } ?? []
        let request = try buildRequest(method: body == nil ? "GET" : "POST", path: path, queryItems: target + query, body: body)
        return try await executeRaw(request, responseLimit: 4 * 1024 * 1024)
    }

    private func missionPageData(_ path: String, host: String?, after: String?) async throws -> (Data, Int) {
        var limit = MissionWire.pageSize
        while true {
            try Task.checkCancellation()
            var query = [URLQueryItem(name: "limit", value: String(limit))]
            if let after { query.append(URLQueryItem(name: "after", value: after)) }
            do {
                return (try await missionData(path, host: host, query: query), limit)
            } catch VaporClientError.httpError(413, _) {
                guard limit > 1 else {
                    throw VaporClientError.httpError(statusCode: 413, message: "This record exceeds the relay size limit. Open it on the owning host with vapor mission.")
                }
                limit = max(1, limit / 2)
            }
        }
    }

    public func missions(host: String?, after: String? = nil) async throws -> MissionPage {
        let (data, limit) = try await missionPageData("/v1/missions", host: host, after: after)
        var page = try MissionWire.decode(MissionPage.self, from: data, localSummaries: mode == .local(.defaultLocal))
        try MissionWire.validate(page, host: host, after: after, limit: limit)
        page.nextCursor = try page.continuation.next(ids: page.missions.map(\.id), limit: limit)
        return page
    }

    private func missionResult(_ data: Data, host: String, id: String) throws -> VaporMission {
        let mission = try MissionWire.decode(VaporMission.self, from: data, localSummaries: mode == .local(.defaultLocal))
        guard SessionIdentity.same(mission.host, host), mission.id == id else { throw VaporClientError.invalidResponse }
        return mission
    }

    public func mission(host: String, id: String) async throws -> VaporMission {
        guard MissionWire.accepts(id: id) else { throw VaporClientError.invalidURL }
        let data = try await missionData("/v1/missions/\(id)", host: host)
        return try missionResult(data, host: host, id: id)
    }

    public func sendMission(_ command: MissionCommand) async throws -> VaporMission {
        guard MissionWire.accepts(id: command.missionId) else { throw VaporClientError.invalidURL }
        let body = try MissionWire.encode(command)
        if mode.isCloudRelay && body.count > 65_536 {
            throw VaporClientError.httpError(statusCode: 400, message: "This change exceeds the relay’s 64 KiB request limit. Shorten the brief or submit it on the owning host.")
        }
        let data = try await missionData("/v1/missions/commands", host: command.host, body: body)
        let result = try missionResult(data, host: command.host, id: command.missionId)
        // A previously received named event can legitimately return the unchanged ledger.
        if command.action.kind != .signal && result.revision <= command.expectedRevision {
            throw VaporClientError.invalidResponse
        }
        return result
    }

    public func missionFuelPool(host: String, id: String) async throws -> MissionFuelPool {
        guard MissionWire.accepts(id: id) else { throw VaporClientError.invalidURL }
        let data = try await missionData("/v1/fuel-pools/\(id)", host: host)
        let pool = try MissionWire.decode(MissionFuelPool.self, from: data)
        guard pool.id == id, SessionIdentity.same(pool.host, host), pool.revision > 0, pool.dailyMicrofuel >= 0,
              pool.weights.count <= 128, pool.weights.allSatisfy({ MissionWire.accepts(id: $0.key) && $0.value > 0 })
        else { throw VaporClientError.invalidResponse }
        return pool
    }

    public func missionPasses(host: String, mission: String, after: String? = nil) async throws -> MissionPassPage {
        guard MissionWire.accepts(id: mission) else { throw VaporClientError.invalidURL }
        let (data, limit) = try await missionPageData("/v1/missions/\(mission)/passes", host: host, after: after)
        var page = try MissionWire.decode(MissionPassPage.self, from: data)
        let ids = page.passes.map(\.id)
        guard SessionIdentity.same(page.host, host), ids.count <= limit, Set(ids).count == ids.count, ids.allSatisfy(MissionWire.accepts),
              page.passes.allSatisfy({ $0.missionId == mission && $0.id != after }) else { throw VaporClientError.invalidResponse }
        page.nextCursor = try page.continuation.next(ids: ids, limit: limit)
        return page
    }

    public func missionQuestion(host: String, project: String, id: String) async throws -> ForumQuestion {
        struct Reply: Decodable { let host: String; let question: ForumQuestion }
        let path = "/v1/forum/questions/" + Self.encodePathSegment(id)
        let data = try await missionData(path, host: host, query: [URLQueryItem(name: "project", value: project)])
        // Forum uses its own explicit wire keys.
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        guard SessionIdentity.same(reply.host, host), SessionIdentity.same(reply.question.id, id), SessionIdentity.same(reply.question.project, project) else { throw VaporClientError.invalidResponse }
        return reply.question
    }

    public func missionRouting(host: String) async throws -> MissionRoutePreferences {
        struct Reply: Decodable { let host: String; let preferences: MissionRoutePreferences }
        let data = try await missionData("/v1/routing/preferences", host: host)
        let reply = try MissionWire.decode(Reply.self, from: data)
        guard SessionIdentity.same(reply.host, host), reply.preferences.version == 1 else { throw VaporClientError.invalidResponse }
        return reply.preferences
    }

    public func previewMission(host: String, project: String, cwd: String, work: MissionWork) async throws -> MissionRoutePreview {
        struct Request: Encodable { let project: String; let cwd: String; let workClass: MissionWork }
        let body = try MissionWire.encode(Request(project: project, cwd: cwd, workClass: work))
        let data = try await missionData("/v1/routing/preview", host: host, body: body)
        let reply = try MissionWire.decode(MissionRoutePreview.self, from: data)
        guard SessionIdentity.same(reply.host, host) else { throw VaporClientError.invalidResponse }
        return reply
    }
}
#endif
