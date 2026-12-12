// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporMacCore

/// Prompts with no session survive a relaunch, and a file this app cannot read loses nothing.
final class PendingDispatchFileTests: XCTestCase {
    private func row(_ id: String, prompt: String = "fix the flaky test", phase: PendingDispatch.Phase = .queued,
                     attachments: [ComposerAttachment] = []) -> PendingDispatch {
        PendingDispatch(id: id, prompt: prompt, composerText: "fix the flaky test", attachments: attachments,
                        project: "vapor", provider: .codex, hostId: "studio", createdAtSecs: 1_765_000_000, phase: phase)
    }

    func testRowsRoundTripWithEverythingEditAndRetryNeed() throws {
        let shot = ComposerAttachment(id: "a1", kind: .image, path: "/shots/one.png", displayName: "one.png")
        let rows = [
            row("dispatch-1", prompt: "fix the flaky test\n\n/shots/one.png", attachments: [shot]),
            row("dispatch-2", phase: .failed("no answer", .timedOut)),
            row("dispatch-3", phase: .failed("rex refused", .refused)),
            row("dispatch-4", phase: .failed("offline", .unreachable)),
            row("dispatch-5", phase: .failed("quit", .interrupted)),
            row("dispatch-6", phase: .failed("lost reply", .unconfirmed), attachments: [shot]),
        ]
        let decoded = try XCTUnwrap(PendingDispatchFile.decode(PendingDispatchFile.encode(rows)))
        XCTAssertEqual(decoded, rows)
        XCTAssertEqual(decoded[0].attachments, [shot])
        XCTAssertEqual(decoded.last?.stateLabel, "Launch unconfirmed")
        XCTAssertEqual(decoded.last?.attachments, [shot])
        XCTAssertTrue(decoded.last?.mayStillStart == true)
        XCTAssertEqual(decoded[0].composerText, "fix the flaky test")
        XCTAssertEqual(decoded[0].sentAtSecs, 1_765_000_000)
    }

    func testPreviousReadersTreatALostLaunchReplyAsInterrupted() throws {
        let input = row("dispatch-1", phase: .failed("lost reply", .unconfirmed))
        let data = try PendingDispatchFile.encode([input])
        let legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let first = try XCTUnwrap((legacy["rows"] as? [[String: Any]])?.first)
        let failure = try XCTUnwrap(first["failure"] as? [String: Any])
        XCTAssertEqual(failure["cause"] as? String, "interrupted")
        XCTAssertEqual(PendingDispatchFile.decode(data)?.first, input)
    }

    func testTheDocumentIsVersionedSnakeCaseJSON() throws {
        let data = try PendingDispatchFile.encode([row("dispatch-1", phase: .failed("no answer", .timedOut))])
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["version"] as? Int, PendingDispatchFile.currentVersion)
        let first = try XCTUnwrap((object["rows"] as? [[String: Any]])?.first)
        XCTAssertEqual(first["sent_at_secs"] as? Int, 1_765_000_000)
        XCTAssertEqual(first["host_id"] as? String, "studio")
        XCTAssertEqual(first["composer_text"] as? String, "fix the flaky test")
        XCTAssertEqual((first["failure"] as? [String: Any])?["cause"] as? String, "timedOut")
        XCTAssertNil(first["attachments"], "nothing is written for a prompt without attachments")
    }

    func testUnknownFieldsAndUnreadableRowsAreTolerated() throws {
        let json = #"""
        {"version": 1, "written_by": "a later build", "rows": [
          {"id": "dispatch-a", "prompt": "keep me", "provider": "claude", "sent_at_secs": 10, "priority": "high",
           "attachments": [{"id": "x", "kind": "hologram", "path": "/p", "display_name": "p"},
                           {"id": "y", "kind": "file", "path": "/q.txt", "display_name": "q.txt", "size": 4}]},
          {"id": "dispatch-b", "prompt": "no time"},
          {"id": "dispatch-c", "prompt": "new cause", "provider": "codex", "sent_at_secs": 12,
           "failure": {"cause": "quarantined", "message": "held", "code": 7}},
          {"id": "", "prompt": "no id", "provider": "claude", "sent_at_secs": 13},
          "not a row"
        ]}
        """#
        let rows = try XCTUnwrap(PendingDispatchFile.decode(Data(json.utf8)))
        XCTAssertEqual(rows.map(\.id), ["dispatch-a", "dispatch-c"], "one bad row never loses the others")
        XCTAssertEqual(rows[0].phase, .queued)
        XCTAssertEqual(rows[0].composerText, "keep me", "the prompt stands in for missing composer text")
        XCTAssertNil(rows[0].project)
        XCTAssertNil(rows[0].hostId)
        XCTAssertEqual(rows[0].attachments.map(\.id), ["y"], "an attachment of an unknown kind is left out")
        XCTAssertEqual(rows[1].phase, .failed("held", .refused), "an unknown cause never adopts a session")
        // The rows left out are counted, so the file can be copied before a save erases them.
        XCTAssertEqual(PendingDispatchFile.decodeCounting(Data(json.utf8))?.skipped, 3)
        XCTAssertEqual(PendingDispatchFile.decodeCounting(Data(#"{"version": 1, "rows": []}"#.utf8))?.skipped, 0)
    }

    func testANewerOrDamagedDocumentIsNotRead() {
        XCTAssertNil(PendingDispatchFile.decode(Data(#"{"version": 2, "rows": []}"#.utf8)))
        XCTAssertNil(PendingDispatchFile.decode(Data(#"{"version": 0, "rows": []}"#.utf8)))
        XCTAssertNil(PendingDispatchFile.decode(Data(#"{"rows": []}"#.utf8)))
        XCTAssertNil(PendingDispatchFile.decode(Data("{".utf8)))
        XCTAssertEqual(PendingDispatchFile.decode(Data(#"{"version": 1, "rows": []}"#.utf8)), [])
    }

    func testARelaunchBringsAQueuedRowBackAsUnanswered() throws {
        let kept = try XCTUnwrap(PendingDispatchFile.decode(PendingDispatchFile.encode([row("dispatch-1")])))
        var ledger = PendingDispatchLedger()
        ledger.restore(kept, interruptedMessage: PendingDispatchFile.interruptedMessage)
        XCTAssertEqual(ledger.pending.map(\.failureCause), [.interrupted])
        XCTAssertEqual(ledger.pending[0].failureMessage, PendingDispatchFile.interruptedMessage)
        XCTAssertTrue(ledger.pending[0].mayStillStart)
    }

    func testARowKeepsItsConnectionAndTheSessionsListedWhenItWasSent() throws {
        let sent = PendingDispatch(id: "dispatch-1", prompt: "p", composerText: "p", project: nil, provider: .claude, hostId: nil,
                                   connection: "relay:vapor.town", knownSessions: ["task-b", "task-a"], createdAtSecs: 10)
        let data = try PendingDispatchFile.encode([sent])
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let first = try XCTUnwrap((object["rows"] as? [[String: Any]])?.first)
        XCTAssertEqual(first["connection"] as? String, "relay:vapor.town")
        XCTAssertEqual(first["known_sessions"] as? [String], ["task-a", "task-b"])
        XCTAssertEqual(PendingDispatchFile.decode(data), [sent])

        // A row written before these were recorded reads as belonging to any connection.
        let older = try XCTUnwrap(PendingDispatchFile.decode(Data(
            #"{"version": 1, "rows": [{"id": "d", "prompt": "p", "provider": "claude", "sent_at_secs": 10}]}"#.utf8)))
        XCTAssertNil(older[0].connection)
        XCTAssertNil(older[0].knownSessions)
    }

    func testTheConnectionKeyNamesTheDaemonAndHoldsNoSecret() throws {
        XCTAssertEqual(RelayConnectionMode.local(.defaultLocal).connectionKey, "local:http://127.0.0.1:7845")
        XCTAssertEqual(RelayConnectionMode.local(try XCTUnwrap(DaemonEndpoint.parse("unix:///run/vapord.sock"))).connectionKey,
                       "local:unix:/run/vapord.sock")
        XCTAssertNotEqual(RelayConnectionMode.local(try XCTUnwrap(DaemonEndpoint.parse("http://studio.local:7845"))).connectionKey,
                          RelayConnectionMode.local(.defaultLocal).connectionKey)
        let relay = RelayConnectionMode.cloudRelay(baseURL: try XCTUnwrap(URL(string: "https://Vapor.Town/api")), token: "secret-token")
        XCTAssertEqual(relay.connectionKey, "relay:vapor.town")
        XCTAssertTrue(relay.connectionKey.hasPrefix(RelayConnectionMode.relayKeyPrefix))
        XCTAssertFalse(relay.connectionKey.contains("secret"))
    }

    func testOnlyAPlainRunOfTheAppGetsTheRealFile() {
        let real = URL(fileURLWithPath: "/real/pending-dispatches.json")
        func resolve(_ arguments: [String], _ environment: [String: String], isTesting: Bool = false) -> String? {
            PendingDispatchFile.location(arguments: arguments, environment: environment, isTesting: isTesting, defaultURL: { real })?.path
        }
        let named = [PendingDispatchFile.pathVariable: "/tmp/pending.json"]
        for arguments in [["Vapor", "--render-snapshots", "/out"], ["Vapor", "--render-marketing", "/out"]] {
            XCTAssertNil(resolve(arguments, [:]))
            XCTAssertNil(resolve(arguments, named))
        }
        XCTAssertNil(resolve(["Vapor"], [:], isTesting: true))
        XCTAssertNil(resolve(["Vapor"], ["VAPOR_MAC_MENU_BAR_JOURNEY": "/out"]))
        XCTAssertNil(resolve(["Vapor"], ["VAPOR_MAC_STATE_PATH": "/tmp/state.json"]), "a fixture run keeps its rows in memory")
        XCTAssertNil(resolve(["Vapor"], ["VAPOR_MAC_STATE_PATH": "/tmp/state.json", "VAPOR_MAC_MARKS_PATH": "/tmp/marks.json"]),
                     "the marks variable does not name this file")
        XCTAssertEqual(resolve(["Vapor"], named), "/tmp/pending.json")
        XCTAssertEqual(resolve(["Vapor"], [:]), real.path)
        XCTAssertEqual(PendingDispatchFile.defaultURL().lastPathComponent, "pending-dispatches.json")
        XCTAssertEqual(PendingDispatchFile.defaultURL().deletingLastPathComponent(),
                       SessionMarksFile.defaultURL().deletingLastPathComponent(), "kept beside the marks file")
    }
}
