// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import Foundation
import os
import SwiftUI
import VaporMacCore

/// A simulated Mac and a read-only HTTP fixture for the shipping phone
/// controls. No camera, multicast, helper execution or host write is allowed.
final class ScheduleJourneyRead: URLProtocol, @unchecked Sendable {
    static let before = #"""
    {"id":"build","host":"studio","revision":4,"status":"paused","balance_microfuel":0,"pending_wake":false,
     "brief":{"title":"Check the latest build","instructions":"Test the latest build.","project":"Releases",
       "cwd":"/work/release","work_class":"taste","daily_microfuel":40000000,"capacity_microfuel":80000000,
       "estimate_microfuel":10000000,"wake":{"kind":"interval","every_secs":3600,"next_at_secs":1893456000}},
     "goals":[]}
    """#
    static let draft = "Check every two hours."
    enum Receipt { case waiting, saved, read }
    static let receipt = OSAllocatedUnfairLock(initialState: Receipt.waiting)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard request.httpMethod == "GET", request.httpBody == nil,
              let url = request.url, url.path == "/v1/missions/build", url.query == "host_id=studio",
              Self.receipt.withLock({ state in
                  guard state == .saved else { return false }
                  state = .read
                  return true
              }),
              let result = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                           headerFields: ["Content-Type": "application/json"])
        else { client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return }
        let updated = Self.before.replacingOccurrences(of: #""revision":4"#, with: #""revision":5"#)
            .replacingOccurrences(of: #""every_secs":3600"#, with: #""every_secs":7200"#)
        client?.urlProtocol(self, didReceive: result, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(updated.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor final class ScheduleJourneyPhone: PhoneScheduleChannel {
    // Neither a closed sheet nor a trip to the background may leave
    // permission to save. A new scan requires the prior channel to close.
    private static let codes = ["C64D210B", "B65F3B18", "78DCA974"]
    private static var live = false
    private static var opened = 0
    private let visit: Int
    private let mission: VaporMission
    private var offer: NearbyMissionSchedule.Offer?
    private(set) var current = true
    var onClose: (() -> Void)?
    static var access: PhoneMissionAccess.Schedule {
        .init(scanner: { scanned, _ in
            AnyView(Button("Use simulated Mac code") { scanned("synthetic") }
                .frame(minHeight: 44).accessibilityIdentifier("vapor.schedule.fixture"))
        }, channel: { try Self(binding: $0, code: $1) })
    }

    private init(binding: Data, code: String) throws {
        mission = try MissionWire.decode(VaporMission.self, from: Data(ScheduleJourneyRead.before.utf8))
        guard code == "synthetic", !Self.live, Self.codes.indices.contains(Self.opened),
              ScheduleJourneyRead.receipt.withLock({ $0 == .waiting }),
              try NearbyMissionSchedule.binding(mission, owner: "synthetic", now: MissionWorkspaceModel.editTime) == binding
        else { throw VaporClientError.invalidResponse }
        visit = Self.opened
        Self.live = true
        Self.opened += 1
    }

    func preview(_ data: Data, matching: @MainActor (String) -> Void) async throws -> Data {
        guard current, offer == nil else { throw VaporClientError.invalidResponse }
        let now = MissionWorkspaceModel.editTime
        let request = try NearbyMissionSchedule.preview(data, for: mission, now: now)
        guard request.prompt == ScheduleJourneyRead.draft else { throw VaporClientError.invalidResponse }
        matching(Self.codes[visit])
        let reply: [String: Any] = [
            "host": "studio", "id": "build", "revision": 4, "request_id": request.requestId,
            "microfuel": 375_000, "kind": "proposal", "status": "paused",
            "proposal_id": String(repeating: "2", count: 32),
            "schedule": ["kind": "interval", "next_at_secs": 1_893_456_000, "time_zone": "UTC", "runs": false] as [String: Any],
            "changes": [["field": "interval_secs", "before": "3600", "after": "7200"]]
        ]
        let preview = try NearbyMissionSchedule.Offer(JSONSerialization.data(withJSONObject: reply),
                                                      request: request, mission: mission, now: now)
        offer = preview
        return preview.reply
    }

    func confirm(_ data: Data) async throws -> Data {
        guard current, visit == Self.codes.count - 1, let offer,
              offer.confirmation(data, mission: mission, now: MissionWorkspaceModel.editTime) != nil,
              ScheduleJourneyRead.receipt.withLock({ state in
                  guard state == .waiting else { return false }
                  state = .saved
                  return true
              })
        else { throw VaporClientError.invalidResponse }
        // The simulated person approved on the Mac, but its reply was lost.
        close()
        throw URLError(.networkConnectionLost)
    }

    func close() {
        guard current else { return }
        current = false
        Self.live = false
        offer = nil
        onClose?()
        onClose = nil
    }
}
#endif
