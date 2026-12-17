// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

private func row(_ host: String?, _ id: String = "same") -> TaskRecord {
    TaskRecord(id: id, prompt: "", title: "", provider: .codex, cwd: "", project: "", rexSession: "",
               state: .waiting, headline: "", createdAtSecs: 1, updatedAtSecs: 2, hostId: host)
}

private func route(_ host: String?, _ id: String? = "same", type: String = "task_updated") throws -> PushRoute {
    var metadata = ["eventType": type]
    metadata["hostId"] = host
    metadata["taskId"] = id
    let data = try JSONEncoder().encode(["vapor": metadata])
    return try JSONDecoder().decode(PushRoute.self, from: data)
}

final class SessionPushPresentationTests: XCTestCase {
    func testAReaderCannotHideAnIncomingSession() throws {
        let target = row("Studio")
        for pane in [CompanionSessionSelection.Reader.history, .archive] {
            var selection = CompanionSessionSelection()
            selection.receive(try route("Studio"))
            selection.reader = pane
            XCTAssertNil(selection.pending)
            selection.receive(try route("Studio"))
            XCTAssertNil(selection.reader)
            XCTAssertEqual(selection.requested(in: [target])?.hostIdentity, target.hostIdentity)
            selection.reader = pane
            selection.open(target)
            XCTAssertNil(selection.reader)
            XCTAssertEqual(selection.inspected(in: [target])?.hostIdentity, target.hostIdentity)
        }
    }

    // spec[verify writing.send.draft-only]
    func testExternalNavigationWaitsForTheMissionEditor() throws {
        let url = try XCTUnwrap(URL(string: "vapor://workspace/page?id=forum&plugin_id=forum&host_id=B"))
        let page = WorkspacePageHandoff(link: try XCTUnwrap(WorkspacePageLink(url)),
                                        mode: .cloudRelay(baseURL: url, token: "fixture"))
        let destinations: [CompanionNavigation.Destination] = [
            .push(try route("A")), .push(try route("B")), .push(try route("B", type: "limit_hit")),
            .page(page), .tab(.pool), .tab(.tasks),
        ]
        for next in destinations {
            var navigation = CompanionNavigation()
            XCTAssertFalse(navigation.deferWhileEditing(next))
            navigation.beginMission()
            let visit = try XCTUnwrap(navigation.mission)
            XCTAssertTrue(navigation.deferWhileEditing(next))
            XCTAssertEqual(navigation.takeRequest(), next)
            // Keep editing consumes the request without closing the editor.
            XCTAssertEqual(navigation.mission, visit)
            XCTAssertNil(navigation.takeRequest())
            XCTAssertTrue(navigation.deferWhileEditing(next))
            navigation.invalidateDecision()
            XCTAssertNotEqual(navigation.mission, visit)
            XCTAssertEqual(navigation.takeRequest(), next)
            XCTAssertTrue(navigation.deferWhileEditing(next))
            navigation.endMission()
            XCTAssertNil(navigation.takeRequest())
            XCTAssertFalse(navigation.deferWhileEditing(next))
        }
    }
}

final class SessionPushTests: XCTestCase {
    func testMissionStaysWithItsMacWhenTheListChanges() {
        var navigation = CompanionNavigation()
        var state = PoolState()
        let first = HostSummary(hostId: "A", name: "Studio", online: true, lastSeenSecs: 1, projectCount: 1, activeTasks: 0)
        let other = HostSummary(hostId: "B", name: "Laptop", online: true, lastSeenSecs: 1, projectCount: 1, activeTasks: 0)
        state.hosts = [first]
        navigation.beginMission()
        let visit = navigation.mission
        func change(_ edit: (inout PoolState) -> Void) {
            let previous = state
            edit(&state)
            if navigation.shouldEndMission(from: previous, to: state) { navigation.endMission() }
        }
        change { $0.hosts.append(other) }
        change { $0.hosts.removeLast() }
        XCTAssertNotNil(visit)
        XCTAssertEqual(navigation.mission, visit)
        change { $0.selectedHostId = "A" }
        XCTAssertNil(navigation.mission)
        navigation.beginMission()
        change { $0.hosts.append(other) }
        XCTAssertNotNil(navigation.mission)
        change { $0.subscriptionRequired = true }
        XCTAssertNil(navigation.mission)
    }

    func testMissingHostDoesNotOpenAnotherMacAfterTheFilterResets() throws {
        var selection = CompanionSessionSelection()
        selection.receive(try route("studio"))
        // A refresh removes the missing Mac and leaves the full list visible.
        XCTAssertNil(selection.requested(in: [row("laptop")]))
        XCTAssertNil(selection.requested(in: [row(nil)]))
        let result = try XCTUnwrap(selection.requested(in: [row("laptop"), row("studio")]))
        XCTAssertEqual(result.hostId, "studio")
        selection.open(result)
        XCTAssertNil(selection.pending)
        XCTAssertNil(selection.inspected(in: [row("laptop")]))
        XCTAssertEqual(selection.inspected(in: [row("studio")])?.id, "same")
    }

    func testSecondNotificationWithTheSameSessionIDSwitchesHosts() throws {
        var selection = CompanionSessionSelection()
        selection.receive(try route("studio"))
        let first = selection.pending
        selection.receive(try route("laptop"))
        XCTAssertNotEqual(first, selection.pending)
        XCTAssertNil(selection.requested(in: [row("studio")]))
        XCTAssertEqual(selection.requested(in: [row("laptop")])?.hostId, "laptop")
        XCTAssertNil(selection.requested(in: [row("laptop"), row("laptop")]))
    }

    func testHostSelectionAndManualOpenCancelPendingNavigation() throws {
        var selection = CompanionSessionSelection()
        selection.receive(try route("studio"))
        selection.cancelPending()
        XCTAssertNil(selection.requested(in: [row("studio")]))
        selection.receive(try route("studio"))
        selection.open(row("laptop"))
        XCTAssertNil(selection.requested(in: [row("studio")]))
        XCTAssertEqual(selection.inspected(in: [row("laptop")])?.hostId, "laptop")
    }

    func testPairingChangeDiscardsBothPendingAndPresentedSessions() throws {
        var selection = CompanionSessionSelection()
        selection.receive(try route("studio"))
        selection.reset()
        XCTAssertNil(selection.requested(in: [row("studio")]))
        selection.open(row("studio"))
        selection.reset()
        XCTAssertNil(selection.inspected(in: [row("studio")]))
    }
}

final class SessionPushIdentityTests: XCTestCase {
    func testRouteRequiresBothIDsAndAnExplicitSessionEvent() throws {
        var selection = CompanionSessionSelection()
        for bad in [try route(nil), try route(""), try route("studio", nil), try route("studio", ""),
                    try route("studio", type: "reset_eligible"), try route("studio", type: "other")] {
            selection.receive(try route("studio"))
            selection.receive(bad)
            XCTAssertNil(selection.pending)
        }
    }

    func testTargetsCompareSeparateHostAndSessionBytesEvenAfterOpening() throws {
        let composed = "caf\u{e9}"
        let decomposed = "cafe\u{301}"
        var selection = CompanionSessionSelection()
        for (host, id, otherHost, otherID) in [
            (composed, "s", decomposed, "s"), ("mac", composed, "mac", decomposed),
            ("left:part", "end", "left", "part:end"),
        ] {
            selection.receive(try route(host, id))
            let before = selection.pending
            XCTAssertNil(selection.requested(in: [row(otherHost, otherID)]))
            selection.open(row(host, id))
            XCTAssertNil(selection.inspected(in: [row(otherHost, otherID)]))
            selection.receive(try route(otherHost, otherID))
            XCTAssertNotEqual(selection.pending, before)
        }
    }

    func testAByteOnlyListRefreshCanResolveAPendingRoute() throws {
        let composed = "caf\u{e9}", decomposed = "cafe\u{301}"
        for (before, after) in [(row(composed), row(decomposed)), (row("studio", composed), row("studio", decomposed))] {
            var selection = CompanionSessionSelection()
            selection.receive(try route(after.hostId, after.id))
            XCTAssertNil(selection.requested(in: [before]))
            XCTAssertNotEqual([before].map(\.hostIdentity), [after].map(\.hostIdentity),
                              "Visible row observation must wake pending push navigation")
            XCTAssertEqual(selection.requested(in: [after])?.hostIdentity, after.hostIdentity)
        }
    }
}
