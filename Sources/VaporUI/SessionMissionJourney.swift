// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG && os(iOS) && targetEnvironment(simulator)
import SwiftUI
import VaporMacCore
import VaporTabLink

/// This rehearsal uses the session's real controls and wire checks. It has
/// no listener, daemon access, scanner permission or live credentials.
@MainActor private final class SessionMissionJourney: PhoneScheduleChannel {
    static let code = ReviewPurpose.sessionMission.prefix + "example"
    static let codes = ["A172F612", "43E7A5B2", "A45A01F2"]
    static var step = 0
    static var paired = false
    private var offer: NearbySessionMission.Offer?
    private(set) var current = true
    var onClose: (() -> Void)?

    init(_ task: TaskRecord, key: Data, code: String) throws {
        guard code == Self.code, !Self.paired, Self.codes.indices.contains(Self.step),
              task.id == "studio-build", task.hostId == "studio", task.sessionId == "build-wrapper",
              try NearbySessionMission.binding(task, owner: "synthetic") == key else {
            throw VaporClientError.invalidResponse
        }
        Self.paired = true
    }

    func preview(_ data: Data, matching: @MainActor (String) -> Void) async throws -> Data {
        guard current, offer == nil else { throw CancellationError() }
        let offer = try NearbySessionMission.Offer(first: data, action: Self.step == 0 ? .keep : .prompt)
        self.offer = offer
        matching(Self.codes[Self.step])
        return try MissionWire.encode(offer)
    }

    func confirm(_ data: Data) async throws -> Data {
        guard current, let offer else { throw CancellationError() }
        self.offer = nil
        let proposal = try offer.proposal(data)
        let state: NearbySessionMission.State
        switch (Self.step, proposal.text) {
        case (0, nil): state = .kept
        case (1, "Check release notes"): state = .declined
        case (2, "Check release notes"): state = .queued
        default: throw VaporClientError.invalidResponse
        }
        Self.step += 1
        return try proposal.reply(state)
    }

    func close() {
        guard current else { return }
        current = false
        Self.paired = false
        onClose?()
    }
}

extension PhoneMissionAccess.Schedule {
    @MainActor public static func rehearseSession(_ task: TaskRecord) -> Self {
        Self(scanner: { scanned, _ in
            AnyView(Button("Use simulated Mac code") { scanned(SessionMissionJourney.code) }
                .frame(minHeight: 44).accessibilityIdentifier("vapor.kept.fixture"))
        }, channel: { try SessionMissionJourney(task, key: $0, code: $1) })
    }
}
#endif
