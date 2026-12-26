// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
import VaporMacCore
@testable import VaporApp

@MainActor
final class SessionInputTests: XCTestCase {
    private let subject = SessionApprovalSubject(hostID: "desk", taskID: "task-3", createdAtSecs: 17, sessionID: "wrapper-1")

    @MainActor private final class CLI {
        let instance = String(repeating: "a", count: 32)
        var generation = String(repeating: "b", count: 32)
        var idle = true
        var turn: String?
        var revision: UInt64? = 7
        var phase = "queued"
        var wrongSubject = false
        var wrongID = false
        var loseReply = false
        var unavailableReads = 0
        var readError: any Error = URLError(.cannotConnectToHost)
        var calls: [String] = []
        var outgoing: [[String: Any]] = []
        var hold: (() async -> Void)?

        func run(_ args: [String], _ input: Data, _ endpoint: DaemonEndpoint) async throws -> Data {
            let op = args[2]
            XCTAssertEqual(args, ["sessions", "input", op, "--stdin"])
            XCTAssertEqual(endpoint, .defaultLocal)
            calls.append(op)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: input) as? [String: Any])
            if op == "read" {
                if let hold { await hold() }
                if unavailableReads > 0 {
                    unavailableReads -= 1
                    throw readError
                }
                var target = body
                if wrongSubject { target["session_id"] = "other" }
                var offer: [String: Any] = [
                    "idle": idle, "target": ["subject": target, "generation": generation, "instance": instance]
                ]
                offer["prompt_revision"] = revision
                offer["steer_turn"] = turn
                return try JSONSerialization.data(withJSONObject: offer)
            }
            outgoing.append(body)
            let id = try XCTUnwrap(body["request_id"] as? String)
            XCTAssertNotNil(id.range(of: "^[a-f0-9]{32}$", options: .regularExpression))
            if op == "send", body["prompt_revision"] as? UInt64 != revision {
                throw VaporClientError.httpError(statusCode: 409, message: "Prompt changed")
            }
            if let hold { await hold() }
            if loseReply { throw URLError(.timedOut) }
            return try JSONSerialization.data(withJSONObject: ["request_id": wrongID ? instance : id, "phase": phase])
        }
    }

    func testOneLineUsesTheSameByteLimitAndCommandExclusionsAsTheHost() {
        let limit = String(repeating: "é", count: 250)
        for line in ["Try another folder", limit, "Is 4/5 enough?", "x#y"] {
            XCTAssertTrue(SessionInput.valid(line))
        }
        for line in ["", " ", " leading", "trailing ", limit + "x", "/stop", "!who", "#memo", "Vapor: hi",
                     "/\u{301}stop", "x@host", "a\rb", "a\nb", "a\u{1b}", "a\u{85}", "a\u{ad}", "a\u{200d}",
                     "a\u{2028}", "a\u{2029}", "a\u{202e}", "\u{3000}a", "x\u{e0001}"] {
            XCTAssertFalse(SessionInput.valid(line), String(reflecting: line))
        }
    }

    // spec[verify session.live.menu] spec[verify session.live.window]
    func testReplyThenQueuePreserveTheWrapperAndNeverStartAnotherSession() async throws {
        let cli = CLI()
        let session = SessionInput(subject: subject, run: cli.run)
        session.draft = "Check the smaller folder"
        XCTAssertNil(session.intent)
        await session.read { true }
        let reply = try XCTUnwrap(session.intent)
        await session.send(reply) { true }
        await session.send(reply) { true }
        XCTAssertEqual(cli.calls, ["read", "send"])
        let body = try XCTUnwrap(cli.outgoing.first)
        XCTAssertEqual(Set(body.keys), ["target", "text", "timing", "request_id", "prompt_revision"])
        XCTAssertEqual(body["timing"] as? String, "reply")
        XCTAssertEqual(body["prompt_revision"] as? UInt64, 7)
        XCTAssertEqual(body["text"] as? String, "Check the smaller folder")
        let target = try XCTUnwrap(body["target"] as? [String: Any])
        XCTAssertEqual(target["instance"] as? String, cli.instance)
        XCTAssertEqual(target["generation"] as? String, cli.generation)
        let received = try XCTUnwrap(target["subject"] as? [String: Any])
        XCTAssertEqual(try JSONDecoder().decode(SessionApprovalSubject.self,
                       from: JSONSerialization.data(withJSONObject: received)), subject)
        let first = try XCTUnwrap(session.items.first)
        XCTAssertEqual(first.phase, .queued)
        session.draft = first.text
        XCTAssertNil(session.intent, "The same pending text cannot be queued from a second surface")
        cli.idle = false
        cli.revision = 8
        await session.read { true }
        session.draft = "Report the result"
        let next = try XCTUnwrap(session.intent)
        await session.send(next) { true }
        let second = try XCTUnwrap(session.items.last)
        XCTAssertEqual(session.items.map(\.text), ["Check the smaller folder", "Report the result"])
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(cli.outgoing.last?["timing"] as? String, "queue")
        XCTAssertEqual(cli.outgoing.last?["prompt_revision"] as? UInt64, 8)
        cli.phase = "cancelled"
        await session.check(second, cancel: true) { true }
        XCTAssertEqual(cli.outgoing.last?["request_id"] as? String, second.id)
        XCTAssertEqual(session.items.last?.phase, .cancelled)
        cli.phase = "submitted"
        await session.check(first) { true }
        await session.check(first, cancel: true) { true }
        XCTAssertEqual(session.items.first?.phase, .submitted)
        XCTAssertNil(session.submittedReplyID, "A late check of an older reply must not move it below the newer one")
        session.dismiss(try XCTUnwrap(session.items.last))
        XCTAssertNil(session.submittedReplyID, "Dismissing a newer item is not another confirmation")
        XCTAssertEqual(cli.calls, ["read", "send", "read", "send", "cancel", "status"])
        XCTAssertEqual(Set(try XCTUnwrap(cli.outgoing.last).keys), ["subject", "request_id"])
        XCTAssertEqual(cli.outgoing.last?["request_id"] as? String, first.id)
    }

    // spec[verify session.live.steer]
    func testSteeringRequiresExplicitChoiceForTheDisplayedWorkingTurn() async throws {
        let cli = CLI()
        let editor = SessionInput(subject: subject, run: cli.run)
        let token = String(repeating: "d", count: 32)
        editor.draft = "Use the other mirror"
        for (idle, turn) in [(true, token), (false, nil), (false, ""), (false, token.uppercased())] {
            cli.idle = idle
            cli.turn = turn
            await editor.read { true }
            XCTAssertFalse(editor.offersSteering)
            XCTAssertNil(editor.steerIntent)
            XCTAssertEqual(editor.intent?.timing, idle ? .reply : .queue)
        }
        cli.turn = token
        await editor.read { true }
        let stale = try XCTUnwrap(editor.steerIntent)
        cli.turn = String(repeating: "e", count: 32)
        await editor.read { true }
        await editor.send(stale) { true }
        let steer = try XCTUnwrap(editor.steerIntent)
        await editor.send(steer) { false }
        XCTAssertTrue(cli.outgoing.isEmpty)
        XCTAssertEqual(editor.intent?.timing, .queue)
        cli.phase = "submitted"
        await editor.send(steer) { true }
        await editor.send(steer) { true }
        XCTAssertEqual(cli.outgoing.count, 1)
        let sent = try XCTUnwrap(cli.outgoing.first)
        XCTAssertEqual(sent["timing"] as? String, "steer")
        XCTAssertEqual(sent["steer_turn"] as? String, cli.turn)
        XCTAssertEqual(sent["prompt_revision"] as? UInt64, 7)
        XCTAssertEqual(sent["text"] as? String, "Use the other mirror")
        XCTAssertTrue(editor.draft.isEmpty)
        await editor.read { true }
        editor.draft = "Next compare the sizes"
        cli.phase = "queued"
        let next = try XCTUnwrap(editor.intent)
        await editor.send(next) { true }
        XCTAssertEqual(cli.outgoing.last?["timing"] as? String, "queue")
        XCTAssertNil(cli.outgoing.last?["steer_turn"])
    }

    func testRefusedOrUncertainSteerKeepsDraftAndNeverQueuesIt() async throws {
        for phase in ["refused", "outcome_unknown", "queued", "timeout"] {
            let cli = CLI()
            cli.idle = false
            cli.turn = String(repeating: "c", count: 32)
            cli.phase = phase
            cli.loseReply = phase == "timeout"
            let editor = SessionInput(subject: subject, run: cli.run)
            editor.draft = "Use the mirror"
            await editor.read { true }
            let steer = try XCTUnwrap(editor.steerIntent)
            await editor.send(steer) { true }
            XCTAssertEqual(editor.draft, "Use the mirror")
            XCTAssertNil(editor.intent)
            XCTAssertNil(editor.steerIntent)
            let item = try XCTUnwrap(editor.items.first)
            XCTAssertTrue(item.steering)
            XCTAssertEqual(item.phase, phase == "refused" ? .refused : .unknown)
            await editor.read { true }
            if phase != "refused" {
                XCTAssertNil(editor.intent)
                XCTAssertNil(editor.steerIntent)
                cli.loseReply = false
                cli.phase = "submitted"
                if phase == "timeout" { editor.draft = "A later edit" }
                await editor.check(item) { true }
                XCTAssertEqual(editor.draft, phase == "timeout" ? "A later edit" : "")
                XCTAssertEqual(cli.outgoing.last?["request_id"] as? String, item.id)
            }
            XCTAssertEqual(cli.calls.filter { $0 == "send" }.count, 1)
        }
    }

    func testSteerReceiptDoesNotWaitForAnEarlierQueuedTurn() async throws {
        let cli = CLI()
        cli.idle = false
        let editor = SessionInput(subject: subject, run: cli.run)
        var earlier: SessionInput.Intent?
        await editor.read(in: .working, wait: { _ in
            editor.draft = "Afterwards check the size"
            earlier = editor.intent
            cli.revision = 8
            cli.turn = String(repeating: "e", count: 32)
        }, while: { true })
        XCTAssertTrue(editor.offersSteering)
        XCTAssertEqual(editor.steerIntent?.promptRevision, 8)
        await editor.send(try XCTUnwrap(earlier)) { true }
        XCTAssertTrue(cli.outgoing.isEmpty)
        XCTAssertEqual(editor.draft, "Afterwards check the size")
        await editor.send(try XCTUnwrap(editor.intent)) { true }
        let queued = try XCTUnwrap(editor.items.first)
        cli.phase = "outcome_unknown"
        editor.draft = "Use the mirror first"
        await editor.send(try XCTUnwrap(editor.steerIntent)) { true }
        let steer = try XCTUnwrap(editor.followUp(in: .working))
        XCTAssertNotEqual(steer.id, queued.id)
        cli.phase = "submitted"
        await editor.follow(steer, while: { true }) { _ in }
        XCTAssertTrue(editor.draft.isEmpty)
        XCTAssertEqual(editor.items.first?.phase, .queued)
        XCTAssertEqual(editor.followUp(in: .working)?.id, queued.id)
        XCTAssertEqual(cli.calls, ["read", "read", "send", "send", "status"])
    }

    func testReturnOnlyAdvancesEditsFromItsOwnFieldAtTheDisplayedPrompt() async throws {
        let cli = CLI()
        let editor = SessionInput(subject: subject, run: cli.run)
        await editor.read { true }
        let keyboard = SessionInput.Keyboard(editor)
        keyboard.type("Check ")
        XCTAssertNil(keyboard.intent)
        keyboard.type("Check this")
        XCTAssertEqual(try XCTUnwrap(keyboard.intent), editor.intent)

        let other = SessionInput.Keyboard(editor)
        other.type("Different")
        other.type("Check this")
        XCTAssertNil(keyboard.intent)
        XCTAssertEqual(try XCTUnwrap(other.intent), editor.intent)
        cli.revision = 8
        await editor.read { true }
        other.type("Finish here")
        XCTAssertNil(other.intent)
        XCTAssertEqual(editor.intent?.promptRevision, 8)
        XCTAssertTrue(cli.outgoing.isEmpty)
    }

    func testOldReplyCannotFollowAChangeOfPromptOnTheSameIdleWrapper() async throws {
        let cli = CLI()
        let editor = SessionInput(subject: subject, run: cli.run)
        editor.draft = "For this prompt only"
        await editor.read { true }
        let old = try XCTUnwrap(editor.intent)
        cli.revision = UInt64.max
        await editor.read { true }
        await editor.send(old) { true }
        XCTAssertTrue(cli.outgoing.isEmpty)
        let displayed = try XCTUnwrap(editor.intent)
        cli.revision = nil
        await editor.read { true }
        XCTAssertNil(editor.intent)
        cli.revision = UInt64.max
        await editor.read { true }
        await editor.send(displayed) { true }
        XCTAssertTrue(cli.outgoing.isEmpty)
        XCTAssertEqual(editor.draft, "For this prompt only")
        await editor.send(try XCTUnwrap(editor.intent)) { true }
        XCTAssertEqual(cli.outgoing.first?["prompt_revision"] as? UInt64, UInt64.max)
        XCTAssertEqual(cli.outgoing.count, 1)
    }

    func testTimeoutAndMismatchedReceiptsDoNotResendOrConsumeANewerEdit() async throws {
        let cli = CLI()
        let session = SessionInput(subject: subject, run: cli.run)
        await session.read { true }
        session.draft = "Review the output"
        let intent = try XCTUnwrap(session.intent)
        cli.loseReply = true
        cli.hold = {
            session.draft = "Another draft"
            await session.send(intent) { true }
        }
        await session.send(intent) { true }
        cli.hold = nil
        cli.loseReply = false
        let lost = try XCTUnwrap(session.items.first)
        XCTAssertEqual(lost.phase, .unknown)
        XCTAssertNil(session.timing)
        XCTAssertEqual(lost.text, "Review the output")
        XCTAssertEqual(session.draft, "Another draft")
        session.draft = lost.text
        XCTAssertNil(session.intent, "A lost acknowledgement does not invite a duplicate")
        await session.check(lost, cancel: true) { true }
        cli.wrongID = true
        cli.phase = "submitted"
        await session.check(lost) { true }
        XCTAssertEqual(session.items.first?.phase, .unknown)
        cli.wrongID = false
        cli.phase = "outcome_unknown"
        await session.check(lost) { true }
        XCTAssertEqual(session.items.first?.phase, .unknown)
        cli.phase = "submitted"
        await session.check(lost) { true }
        XCTAssertEqual(session.items.first?.phase, .submitted)
        XCTAssertEqual(cli.calls, ["read", "send", "status", "status", "status"])
        XCTAssertTrue(cli.outgoing.allSatisfy { ($0["request_id"] as? String) == lost.id })
    }

    func testDisconnectStopsAutomaticChecksForAnUncertainReply() async throws {
        let cli = CLI()
        let editor = SessionInput(subject: subject, run: cli.run)
        await editor.read { true }
        editor.draft = "Check the log"
        cli.loseReply = true
        await editor.send(try XCTUnwrap(editor.intent)) { true }
        let turn = try XCTUnwrap(editor.followUp(in: .idle))
        await editor.follow(turn, while: { true }) { delay in
            if delay == .seconds(3) { editor.invalidate() }
        }
        cli.loseReply = false
        await editor.read { true }
        let lost = try XCTUnwrap(editor.items.first)
        XCTAssertEqual(lost.phase, .unknown)
        XCTAssertFalse(editor.checksStatus(of: lost))
        XCTAssertNil(editor.followUp(in: .idle))
        await editor.follow(turn, while: { true }) { _ in XCTFail("Stale timer after reconnect") }
        XCTAssertEqual(cli.calls, ["read", "send", "status", "status", "read"])
        cli.phase = "submitted"
        await editor.check(lost) { true }
        XCTAssertEqual(editor.items.first?.phase, .submitted)
        XCTAssertEqual(cli.calls.last, "status")
    }

    func testRecoveringAnEarlierQueueKeepsTheLaterReceiptsRemainingCheck() async throws {
        let cli = CLI()
        let editor = SessionInput(subject: subject, run: cli.run)
        for text in ["Earlier reply", "Later reply"] {
            await editor.read { true }
            editor.draft = text
            cli.loseReply = true
            await editor.send(try XCTUnwrap(editor.intent)) { true }
            let turn = try XCTUnwrap(editor.followUp(in: .working))
            var visible = true
            await editor.follow(turn, while: { visible }) { delay in
                if text == "Later reply" && delay == .seconds(3) { visible = false }
            }
        }
        let earlier = try XCTUnwrap(editor.items.first)
        let later = try XCTUnwrap(editor.items.last)
        XCTAssertEqual(editor.followUp(in: .working)?.id, later.id)
        cli.loseReply = false
        cli.phase = "queued"
        await editor.check(earlier) { true }
        let first = try XCTUnwrap(editor.followUp(in: .working))
        XCTAssertEqual(first.id, earlier.id)
        cli.phase = "submitted"
        await editor.follow(first, while: { true }) { _ in }
        let second = try XCTUnwrap(editor.followUp(in: .working))
        XCTAssertEqual(second.id, later.id)
        cli.loseReply = true
        var delays = [Duration]()
        await editor.follow(second, while: { true }) { delays.append($0) }
        XCTAssertEqual(delays.first, .seconds(3))
        XCTAssertGreaterThanOrEqual(delays.reduce(.zero, +), .seconds(60))
        XCTAssertNil(editor.followUp(in: .working))
        XCTAssertEqual(editor.items.map(\.phase), [.submitted, .unknown])
        XCTAssertEqual(cli.calls.filter { $0 == "send" }.count, 2)
    }

    func testLostReceiptChecksTheOriginalRequestWithoutSendingItAgain() async throws {
        for settles in [true, false] {
            let cli = CLI()
            let editor = SessionInput(subject: subject, run: cli.run)
            await editor.read { true }
            editor.draft = "Read this reply"
            cli.loseReply = true
            await editor.send(try XCTUnwrap(editor.intent)) { true }
            let item = try XCTUnwrap(editor.items.first)
            XCTAssertEqual(item.phase, .unknown)
            XCTAssertNil(editor.intent)
            let turn = try XCTUnwrap(editor.followUp(in: .idle))
            XCTAssertEqual(turn.id, item.id)
            editor.draft = "Keep my next edit"
            var delays = [Duration]()
            await editor.follow(turn, while: { true }) { delay in
                delays.append(delay)
                cli.loseReply = false
                cli.phase = "submitted"
                cli.wrongID = !settles
            }
            if settles {
                XCTAssertEqual(delays, [.seconds(1)])
            } else {
                XCTAssertGreaterThanOrEqual(delays.reduce(.zero, +), .seconds(60))
                XCTAssertLessThan(delays.reduce(.zero, +), .seconds(90))
            }
            XCTAssertNil(editor.followUp(in: .working))
            XCTAssertEqual(editor.items.first?.phase, settles ? .submitted : .unknown)
            XCTAssertEqual(editor.draft, "Keep my next edit")
            XCTAssertNil(editor.timing)
            XCTAssertEqual(cli.calls, ["read", "send"] + Array(repeating: "status", count: delays.count))
            XCTAssertTrue(cli.outgoing.allSatisfy { $0["request_id"] as? String == item.id })
            if !settles {
                cli.wrongID = false
                await editor.check(try XCTUnwrap(editor.items.first)) { true }
                XCTAssertEqual(editor.items.first?.phase, .submitted)
            }
        }
    }

    func testASecondMissingReceiptWaitsItsTurnAndGetsItsOwnChecks() async throws {
        let cli = CLI()
        let editor = SessionInput(subject: subject, run: cli.run)
        await editor.read { true }
        editor.draft = "First turn"
        await editor.send(try XCTUnwrap(editor.intent)) { true }
        let first = try XCTUnwrap(editor.followUp(in: .working))
        editor.draft = "Next turn"
        cli.loseReply = true
        await editor.send(try XCTUnwrap(editor.intent)) { true }
        XCTAssertEqual(editor.followUp(in: .working), first)
        cli.loseReply = false
        cli.phase = "submitted"
        await editor.follow(first, while: { true }) { _ in }
        let second = try XCTUnwrap(editor.followUp(in: .working))
        XCTAssertNotEqual(first.id, second.id)
        var open = true
        await editor.follow(second, while: { open }) { _ in open = false }
        XCTAssertEqual(cli.calls, ["read", "send", "send", "status"])
        var delays = [Duration]()
        await editor.follow(second, while: { true }) { delays.append($0) }
        XCTAssertEqual(delays, [.seconds(1)])
        XCTAssertEqual(editor.items.map(\.phase), [.submitted, .submitted])
        XCTAssertEqual(cli.calls, ["read", "send", "send", "status", "status"])
        XCTAssertEqual(cli.outgoing.suffix(2).compactMap { $0["request_id"] as? String }, [first.id, second.id])
    }

    func testOnlyUnclaimedTurnsCanBeCancelledAndTheQueueIsBounded() async throws {
        let cli = CLI()
        let editor = SessionInput(subject: subject, run: cli.run)
        cli.idle = false
        await editor.read { true }
        for index in 0..<8 {
            editor.draft = "Turn \(index)"
            await editor.send(try XCTUnwrap(editor.intent)) { true }
        }
        editor.draft = "Next draft"
        XCTAssertNil(editor.intent)
        let first = try XCTUnwrap(editor.items.first)
        editor.dismiss(first)
        XCTAssertEqual(editor.items.count, 8)
        cli.phase = "submitted"
        await editor.check(first, cancel: true) { true }
        XCTAssertEqual(editor.items.first?.phase, .submitted, "The wrapper took it before the cancellation")
        XCTAssertNotNil(editor.intent)
        for (index, phase) in [(1, SessionInput.Phase.expired), (2, .refused)] {
            let item = editor.items[index]
            cli.phase = phase.rawValue
            await editor.check(item) { true }
            XCTAssertEqual(editor.items[index].phase, phase)
        }
        XCTAssertEqual(editor.draft, "Next draft")
        XCTAssertEqual(cli.calls.filter { $0 == "send" }.count, 8)
    }

    // spec[verify naming.compat.features]
    func testOpeningASessionRechecksOneMissingOfferWithoutAnotherStateChange() async {
        for state in [TaskState.working, .idle] {
            let cli = CLI()
            cli.unavailableReads = 1
            cli.idle = state == .idle
            let editor = SessionInput(subject: subject, run: cli.run)
            var delays = [Duration]()
            await editor.read(in: state, wait: { delay in
                delays.append(delay)
                XCTAssertNil(editor.intent)
                XCTAssertEqual(editor.loading, delay == .seconds(1))
            }, while: { true })
            XCTAssertEqual(delays, state == .idle ? [.seconds(1)] : [.seconds(1), .seconds(6)])
            XCTAssertEqual(cli.calls, state == .idle ? ["read", "read"] : ["read", "read", "read"])
            XCTAssertEqual(editor.timing, state == .idle ? .reply : .queue)
            XCTAssertFalse(editor.loading)
            XCTAssertTrue(cli.outgoing.isEmpty)
        }
    }

    func testFirstReadRecoveryStopsOnEditsSelectionChangesAndANewerMenuRead() async {
        for change in ["draft", "moved", "invalidated", "menu", "edit during read"] {
            let cli = CLI()
            cli.unavailableReads = 1
            let editor = SessionInput(subject: subject, run: cli.run)
            var visible = true
            var waits = 0
            await editor.read(in: .working, onOffer: { XCTFail("A superseded read reported an offer") }, wait: { _ in
                waits += 1
                switch change {
                case "draft": editor.draft = "Do this first"
                case "moved": visible = false
                case "invalidated": editor.invalidate()
                case "menu":
                    cli.revision = 9
                    await editor.read { true }
                default: cli.hold = { editor.draft = "Do this first" }
                }
            }, while: { visible })
            XCTAssertEqual(waits, 1, change)
            XCTAssertFalse(editor.loading, change)
            XCTAssertTrue(cli.outgoing.isEmpty, change)
            if change == "menu" {
                editor.draft = "Question"
                XCTAssertEqual(editor.intent?.promptRevision, 9)
            } else {
                XCTAssertNil(editor.timing, change)
                if change == "draft" || change == "edit during read" {
                    XCTAssertEqual(editor.draft, "Do this first")
                }
            }
            let reread = change == "menu" || change == "edit during read"
            XCTAssertEqual(cli.calls, reread ? ["read", "read"] : ["read"], change)
        }
    }

    func testRecoveryDoesNotLoopOrAdoptAnInvalidOfferOrAnEditedDraft() async {
        for mode in ["offline", "different", "invalid", "draft", "cancelled", "interrupted", "timeout", "closed"] {
            let cli = CLI()
            cli.unavailableReads = 2
            let editor = SessionInput(subject: subject, run: cli.run)
            if mode == "different" { cli.unavailableReads = 0; cli.wrongSubject = true }
            if mode == "invalid" { cli.unavailableReads = 0; cli.revision = nil }
            if mode == "draft" { editor.draft = "Keep this draft" }
            if mode == "interrupted" { cli.readError = CancellationError() }
            if mode == "timeout" { cli.readError = URLError(.timedOut) }
            if mode == "closed" { cli.readError = URLError(.cancelled) }
            if mode == "cancelled" { cli.hold = { withUnsafeCurrentTask { $0?.cancel() } } }
            var waits = 0
            await Task { @MainActor in
                await editor.read(in: .idle, wait: { _ in waits += 1 }, while: { true })
            }.value
            XCTAssertEqual(waits, mode == "offline" ? 1 : 0, mode)
            XCTAssertEqual(cli.calls, mode == "offline" ? ["read", "read"] : ["read"], mode)
            XCTAssertFalse(editor.loading)
            XCTAssertNil(editor.timing)
            XCTAssertEqual(editor.draft, mode == "draft" ? "Keep this draft" : "")
            XCTAssertTrue(cli.outgoing.isEmpty)
        }
    }

    func testIdleRowChecksAnEmptyPromptOnceWithoutChangingAnEditedQueue() async throws {
        let cli = CLI()
        let editor = SessionInput(subject: subject, run: cli.run)
        cli.idle = false
        cli.turn = String(repeating: "d", count: 32)
        await editor.read(in: .working, wait: { _ in XCTFail("An available turn needs no second read") }) { true }
        cli.turn = nil
        XCTAssertEqual(editor.timing, .queue)
        var offers = 0
        await editor.read(in: .idle, onOffer: { offers += 1 }, wait: { delay in
            XCTAssertEqual(offers, 1)
            XCTAssertEqual(delay, .seconds(6))
            XCTAssertEqual(editor.timing, .queue)
            cli.idle = true
            cli.hold = {
                XCTAssertFalse(editor.loading)
                XCTAssertEqual(editor.timing, .queue)
            }
        }) { true }
        XCTAssertEqual(offers, 1)
        XCTAssertEqual(editor.timing, .reply)
        XCTAssertEqual(cli.calls, ["read", "read", "read"])

        cli.hold = nil
        cli.idle = false
        await editor.read(in: .idle, wait: { _ in }) { true }
        XCTAssertEqual(cli.calls.count, 5, "A still busy offer must not start another check")
        await editor.read(in: .idle, wait: { _ in editor.draft = "Keep this" }) { true }
        XCTAssertEqual(cli.calls.count, 6)
        XCTAssertEqual(editor.intent?.timing, .queue)
        editor.draft = ""
        await editor.read(in: .idle, wait: { _ in
            cli.idle = true
            cli.hold = { editor.draft = "Typed during the check" }
        }) { true }
        XCTAssertEqual(editor.draft, "Typed during the check")
        let intent = try XCTUnwrap(editor.intent)
        XCTAssertEqual(intent.timing, .queue)
        cli.hold = nil
        await editor.send(intent) { true }
        cli.idle = false
        await editor.read(in: .idle, wait: { _ in XCTFail("Do not refresh over an unsettled receipt") }) { true }
        XCTAssertEqual(cli.calls.count, 10)
    }

    func testIdleCheckCannotReviveAnEarlierReadOrAdoptAnotherWrapper() async {
        let cli = CLI()
        let editor = SessionInput(subject: subject, run: cli.run)
        cli.idle = false
        await editor.read(in: .idle, wait: { _ in
            cli.idle = true
            cli.generation = String(repeating: "c", count: 32)
        }) { true }
        XCTAssertNil(editor.timing)
        cli.idle = false
        await editor.read(in: .idle, wait: { _ in
            cli.hold = {
                cli.hold = nil
                await editor.read { true }
                cli.idle = true
            }
        }) { true }
        XCTAssertEqual(editor.timing, .queue)
        cli.idle = false
        let before = editor.readRequest
        await Task {
            await editor.read(in: .idle, wait: { _ in withUnsafeCurrentTask { $0?.cancel() } }) { true }
        }.value
        XCTAssertEqual(editor.readRequest, before + 1)
        XCTAssertEqual(editor.timing, .queue)
        XCTAssertEqual(cli.calls.count, 6)
        XCTAssertTrue(cli.outgoing.isEmpty)
    }

    func testSurvivingSurfaceRereadsOnlyAfterTheLatestOfferReadIsInterrupted() async throws {
        let cli = CLI()
        let editor = SessionInput(subject: subject, run: cli.run)
        editor.draft = "Use the next prompt"
        await editor.read { true }
        let stale = try XCTUnwrap(editor.intent)
        let first = editor.readRequest
        var menu = true
        cli.hold = { menu = false }
        await editor.read { menu }
        XCTAssertNil(editor.intent)
        XCTAssertFalse(editor.loading)
        XCTAssertNotEqual(editor.readRequest, first)

        cli.hold = nil
        cli.revision = 8
        if editor.readRequest != first { await editor.read { true } }
        XCTAssertEqual(editor.intent?.promptRevision, 8)
        await editor.send(stale) { true }
        XCTAssertTrue(cli.outgoing.isEmpty)

        let recovered = editor.readRequest
        menu = true
        cli.hold = {
            cli.hold = nil
            await editor.read { true }
            menu = false
        }
        await editor.read { menu }
        XCTAssertEqual(editor.intent?.promptRevision, 8)
        cli.wrongSubject = true
        await editor.read { true }
        XCTAssertNil(editor.intent)
        XCTAssertEqual(editor.readRequest, recovered, "Superseded and invalid responses cannot start a retry")

        cli.wrongSubject = false
        cli.hold = { withUnsafeCurrentTask { $0?.cancel() } }
        await Task { await editor.read { true } }.value
        XCTAssertNil(editor.intent)
        XCTAssertEqual(editor.readRequest, recovered + 1)
        cli.hold = { editor.invalidate() }
        await editor.read { true }
        XCTAssertEqual(editor.readRequest, recovered + 1, "Invalidation retires an in-flight read")
        XCTAssertEqual(editor.draft, "Use the next prompt")
    }

    func testBusyStatusReadLeavesTheSurvivingSurfaceItsRemainingChecks() async throws {
        for manual in [false, true] {
            let cli = CLI()
            let editor = SessionInput(subject: subject, run: cli.run)
            editor.draft = "Wait for the next turn"
            await editor.read { true }
            await editor.send(try XCTUnwrap(editor.intent)) { true }
            let queued = try XCTUnwrap(editor.items.first)
            let turn = try XCTUnwrap(editor.followUp(in: .working))
            let start = editor.resumeChecks
            var window = true
            cli.hold = {
                cli.hold = nil
                // A second surface reaches its deadline while the window's CLI is stalled.
                await editor.follow(turn, while: { true }) { _ in }
                XCTAssertEqual(editor.resumeChecks, start)
                window = false
            }
            if manual {
                await editor.check(queued) { window }
            } else {
                await editor.follow(turn, while: { window }) { _ in }
            }
            XCTAssertEqual(cli.calls, ["read", "send", "status"])
            XCTAssertEqual(editor.resumeChecks, start + 1)
            var waits: [Duration] = []
            await editor.follow(turn, while: { true }) { delay in
                waits.append(delay)
                if delay == .seconds(3) { cli.phase = "submitted" }
            }
            XCTAssertEqual(waits, manual ? [.seconds(1), .seconds(2), .seconds(3)] : [.seconds(2), .seconds(3)])
            XCTAssertEqual(editor.items.first?.phase, .submitted)
            XCTAssertNil(editor.followUp(in: .working))
            XCTAssertEqual(cli.calls.filter { $0 == "status" }.count, manual ? 4 : 3)
            XCTAssertEqual(editor.resumeChecks, start + 1, "Uncontested reads never restart the schedule")
            XCTAssertEqual(cli.calls.filter { $0 == "send" }.count, 1)
            XCTAssertTrue(cli.outgoing.allSatisfy { $0["request_id"] as? String == queued.id })
        }
    }

    // spec[verify session.live.retry] spec[verify session.live.outcome]
    func testSlowSessionKeepsCheckingTheClaimWithoutAnotherSend() async throws {
        let cli = CLI()
        let editor = SessionInput(subject: subject, run: cli.run)
        await editor.read { true }
        editor.draft = "Use the first example"
        await editor.send(try XCTUnwrap(editor.intent)) { true }
        let item = try XCTUnwrap(editor.items.first)
        let follow = try XCTUnwrap(editor.followUp(in: .idle))
        var elapsed = Duration.zero
        await editor.follow(follow, while: { true }) { delay in
            elapsed += delay
            cli.phase = elapsed < .seconds(52) ? "outcome_unknown" : "submitted"
        }
        XCTAssertEqual(editor.submittedReplyID, item.id)
        XCTAssertEqual(cli.calls.filter { $0 == "send" }.count, 1)
        XCTAssertTrue(cli.outgoing.allSatisfy { $0["request_id"] as? String == item.id })
        XCTAssertNil(editor.followUp(in: .idle))
    }

    func testMenuAndWindowShareOneBoundedFollowUpForTheHeadOfTheQueue() async throws {
        let cli = CLI()
        let editor = SessionInput(subject: subject, run: cli.run)
        cli.idle = false
        await editor.read { true }
        for text in ["First", "Second"] {
            editor.draft = text
            await editor.send(try XCTUnwrap(editor.intent)) { true }
        }
        let first = try XCTUnwrap(editor.items.first)
        let work = try XCTUnwrap(editor.followUp(in: .working))
        XCTAssertTrue(editor.items.allSatisfy { editor.checksStatus(of: $0) })
        var visible = true
        await editor.follow(work, while: { visible }) { _ in visible = false }
        XCTAssertEqual(cli.calls, ["read", "send", "send"], "Closing the surface prevented the request")

        var delays: [Duration] = []
        await editor.follow(work, while: { true }) { _ in
            // Both surfaces observed the queue before the first status read.
            await editor.follow(work, while: { true }) { delays.append($0) }
        }
        XCTAssertEqual(Array(delays.prefix(3)), [.seconds(1), .seconds(2), .seconds(3)])
        XCTAssertGreaterThanOrEqual(delays.reduce(.zero, +), .seconds(60))
        XCTAssertEqual(cli.calls.filter { $0 == "status" }.count, delays.count)
        XCTAssertTrue(cli.outgoing.dropFirst(2).allSatisfy { $0["request_id"] as? String == first.id })
        XCTAssertFalse(editor.items.contains { editor.checksStatus(of: $0) })
        let idle = try XCTUnwrap(editor.followUp(in: .idle))
        await editor.follow(idle, while: { true }) { delay in
            if delay == .seconds(2) { cli.phase = "submitted" }
        }
        XCTAssertEqual(cli.calls.filter { $0 == "status" }.count, delays.count + 2)
        XCTAssertEqual(editor.items.map(\.phase), [.submitted, .queued])
        XCTAssertNotEqual(editor.followUp(in: .idle), idle)
    }

    // spec[verify session.live.outcome]
    func testClaimRacingCancelWhileSleepingKeepsCheckingTheSameReply() async throws {
        let cli = CLI()
        let editor = SessionInput(subject: subject, run: cli.run)
        editor.draft = "Keep the example"
        await editor.read { true }
        await editor.send(try XCTUnwrap(editor.intent)) { true }
        let queued = try XCTUnwrap(editor.items.first)
        let turn = try XCTUnwrap(editor.followUp(in: .idle))
        var waits = [Duration]()
        await editor.follow(turn, while: { true }) { delay in
            waits.append(delay)
            if waits.count == 2 {
                cli.phase = "outcome_unknown"
                await editor.check(queued, cancel: true) { true }
                cli.phase = "submitted"
            }
        }
        XCTAssertEqual(waits, [.seconds(1), .seconds(2), .seconds(1)])
        XCTAssertEqual(editor.submittedReplyID, queued.id)
        XCTAssertEqual(cli.calls, ["read", "send", "status", "cancel", "status"])
        XCTAssertTrue(cli.outgoing.allSatisfy { $0["request_id"] as? String == queued.id })
    }

    func testManualCheckOfAnOldQueueWakesConfirmationWithoutAnotherSend() async throws {
        let cli = CLI()
        let editor = SessionInput(subject: subject, run: cli.run)
        editor.draft = "Review the change"
        await editor.read { true }
        await editor.send(try XCTUnwrap(editor.intent)) { true }
        let turn = try XCTUnwrap(editor.followUp(in: .idle))
        await editor.follow(turn, while: { true }) { _ in }
        let first = try XCTUnwrap(editor.items.first)
        XCTAssertFalse(editor.checksStatus(of: first))
        let resume = editor.resumeChecks
        cli.phase = "outcome_unknown"
        await editor.check(first) { true }
        XCTAssertEqual(editor.resumeChecks, resume + 1)
        cli.phase = "submitted"
        await editor.follow(turn, while: { true }) { _ in }
        XCTAssertEqual(editor.submittedReplyID, first.id)
        XCTAssertEqual(cli.calls.filter { $0 == "send" }.count, 1)
    }

    func testAClaimKeepsTheRemainingChecksWithoutAllowingAnotherSend() async throws {
        for settles in [true, false] {
            let cli = CLI()
            let editor = SessionInput(subject: subject, run: cli.run)
            await editor.read { true }
            for line in ["Next turn", "Queued behind it"] {
                editor.draft = line
                await editor.send(try XCTUnwrap(editor.intent)) { true }
            }
            let first = try XCTUnwrap(editor.items.first)
            let turn = try XCTUnwrap(editor.followUp(in: .idle))
            cli.phase = "outcome_unknown"
            var visible = true
            await editor.follow(turn, while: { visible }) { delay in
                if delay == .seconds(2) { visible = false }
            }
            XCTAssertEqual(editor.items[0].phase, .unknown)
            editor.draft = first.text
            XCTAssertNil(editor.intent)
            await editor.check(editor.items[0], cancel: true) { true }

            let changed = try XCTUnwrap(editor.followUp(in: .working))
            XCTAssertEqual(changed.id, first.id)
            var delays: [Duration] = []
            await editor.follow(changed, while: { true }) { delay in
                delays.append(delay)
                if settles && delay == .seconds(3) { cli.phase = "submitted" }
            }
            if settles {
                XCTAssertEqual(delays, [.seconds(2), .seconds(3)])
            } else {
                XCTAssertGreaterThanOrEqual(delays.reduce(.zero, +), .seconds(60))
                XCTAssertLessThan(delays.reduce(.zero, +), .seconds(90))
            }
            XCTAssertEqual(cli.calls, ["read", "send", "send", "status", "status"] + Array(repeating: "status", count: delays.count))
            XCTAssertTrue(cli.outgoing.dropFirst(2).allSatisfy { $0["request_id"] as? String == first.id })
            XCTAssertEqual(editor.items.map(\.phase), [settles ? .submitted : .unknown, .queued])
            XCTAssertEqual(editor.followUp(in: .idle)?.id, editor.items.last?.id)
        }
    }

    func testCancelCanOvertakeAStatusCheckWithoutRevivingTheQueuedTurn() async throws {
        let cli = CLI()
        let editor = SessionInput(subject: subject, run: cli.run)
        cli.idle = false
        await editor.read { true }
        editor.draft = "Wait for a free prompt"
        await editor.send(try XCTUnwrap(editor.intent)) { true }
        let item = try XCTUnwrap(editor.items.first)
        cli.hold = {
            cli.hold = nil
            cli.phase = "cancelled"
            await editor.check(item, cancel: true) { true }
            cli.phase = "queued"
        }
        await editor.check(item) { true }
        XCTAssertEqual(cli.calls, ["read", "send", "status", "cancel"])
        XCTAssertEqual(editor.items.first?.phase, .cancelled)
    }

    func testStaleOrMalformedTargetsAndLateReceiptsCannotArmAnotherVisit() async throws {
        let cli = CLI()
        let session = SessionInput(subject: subject, run: cli.run)
        session.draft = "Read this"
        cli.wrongSubject = true
        await session.read { true }
        XCTAssertNil(session.intent)
        cli.wrongSubject = false
        cli.generation = String(repeating: "F", count: 32)
        await session.read { true }
        XCTAssertNil(session.intent)
        cli.generation = String(repeating: "a", count: 32)
        await session.read { true }
        let first = try XCTUnwrap(session.intent)
        cli.generation = String(repeating: "b", count: 32)
        await session.read { true }
        await session.send(first) { true }
        let current = try XCTUnwrap(session.intent)
        await session.send(current) { false }
        XCTAssertTrue(cli.outgoing.isEmpty)
        cli.phase = "submitted"
        cli.hold = { session.invalidate() }
        await session.send(current) { true }
        XCTAssertEqual(session.items.first?.phase, .unknown)
        XCTAssertNil(session.intent)
        XCTAssertEqual(cli.calls.filter { $0 == "send" }.count, 1)
    }

    func testChangedIdlePromptAndSubmittedReplyNeedANewOfferWithoutLeaving() async throws {
        let cli = CLI()
        let editor = SessionInput(subject: subject, run: cli.run)
        editor.draft = "Check this prompt"
        await editor.read { true }
        let old = try XCTUnwrap(editor.intent)
        cli.revision = 8
        await editor.send(old) { true }
        let unknown = try XCTUnwrap(editor.items.first)
        XCTAssertEqual(unknown.phase, .unknown)
        XCTAssertNil(editor.timing, "Show Check session on the same idle row")
        cli.loseReply = true
        await editor.check(unknown) { true }
        cli.loseReply = false
        XCTAssertEqual(cli.outgoing.last?["request_id"] as? String, unknown.id)
        editor.dismiss(unknown)
        editor.draft = unknown.text
        XCTAssertNil(editor.intent)
        await editor.send(old) { true }
        await editor.read { true }
        XCTAssertEqual(cli.calls, ["read", "send", "status", "read"])
        let fresh = try XCTUnwrap(editor.intent)
        XCTAssertEqual(fresh.promptRevision, 8)
        cli.phase = "submitted"
        await editor.send(fresh) { true }
        XCTAssertEqual(editor.items.last?.phase, .submitted)
        let sent = try XCTUnwrap(editor.items.last)
        XCTAssertEqual(editor.submittedReplyID, sent.id)
        XCTAssertEqual(sent.text, "Check this prompt")
        editor.draft = "Another question"
        editor.dismiss(sent)
        XCTAssertNil(editor.submittedReplyID)
        XCTAssertEqual(editor.draft, "Another question")
        XCTAssertNil(editor.timing)
        XCTAssertEqual(cli.calls.last, "send")
    }

    func testCancellingANewerReplyCannotReorderAnOlderConfirmation() async throws {
        let cli = CLI()
        cli.idle = false
        let editor = SessionInput(subject: subject, run: cli.run)
        for message in ["First", "Second"] {
            await editor.read { true }
            editor.draft = message
            await editor.send(try XCTUnwrap(editor.intent)) { true }
        }
        cli.phase = "cancelled"
        await editor.check(try XCTUnwrap(editor.items.last), cancel: true) { true }
        editor.dismiss(try XCTUnwrap(editor.items.last))
        XCTAssertEqual(editor.items.map(\.text), ["First"])
        cli.phase = "submitted"
        await editor.check(try XCTUnwrap(editor.items.first)) { true }
        XCTAssertEqual(editor.items.first?.phase, .submitted)
        XCTAssertNil(editor.submittedReplyID)
    }

    func testACommandTypedByHandIsPartOfTheOutgoingMessage() async throws {
        let cli = CLI()
        let editor = SessionInput(subject: subject, run: cli.run)
        let typed = "Explain Browser context: vapor-browser context example"
        editor.draft = typed
        await editor.read { true }
        let request = try XCTUnwrap(editor.intent)
        await editor.send(request) { true }
        let pending = try XCTUnwrap(editor.items.first)
        XCTAssertEqual(pending.text, typed)
        XCTAssertFalse(pending.hasBrowserContext)
        XCTAssertNil(editor.submittedReplyID)
        cli.phase = "submitted"
        await editor.check(pending) { true }
        XCTAssertEqual(editor.submittedReplyID, pending.id)
        XCTAssertEqual(editor.items.first?.text, typed)
        XCTAssertEqual(cli.calls.filter { $0 == "send" }.count, 1)
    }

    func testSubmissionUsesUpAnIdleOfferButNotANewerOne() async throws {
        for refreshed in [false, true] {
            let cli = CLI()
            let editor = SessionInput(subject: subject, run: cli.run)
            editor.draft = "First turn"
            await editor.read { true }
            await editor.send(try XCTUnwrap(editor.intent)) { true }
            editor.draft = "Second turn"
            if refreshed {
                cli.revision = 8
                await editor.read { true }
            }
            cli.phase = "submitted"
            let before = editor.readRequest
            await editor.check(try XCTUnwrap(editor.items.first)) { true }
            XCTAssertEqual(editor.readRequest, refreshed ? before : before + 1)
            XCTAssertEqual(editor.intent?.promptRevision, refreshed ? 8 : nil)
            XCTAssertEqual(editor.draft, "Second turn")
        }
    }

    func testLosingStatusKeepsTheKnownQueueAndItsRemainingChecks() async throws {
        let cli = CLI()
        let editor = SessionInput(subject: subject, run: cli.run)
        editor.draft = "Next turn"
        await editor.read { true }
        await editor.send(try XCTUnwrap(editor.intent)) { true }
        let queued = try XCTUnwrap(editor.items.first)
        let follow = try XCTUnwrap(editor.followUp(in: .idle))
        cli.loseReply = true
        var steps = 0
        await editor.follow(follow, while: { true }) { _ in
            steps += 1
            XCTAssertEqual(editor.items.first, queued)
            if steps == 3 {
                cli.loseReply = false
                cli.wrongID = true
            }
        }
        XCTAssertGreaterThan(steps, 3)
        XCTAssertEqual(editor.items.first, queued)
        await editor.follow(follow, while: { true }) { _ in XCTFail("Budget exhausted") }
        cli.wrongID = false
        cli.phase = "cancelled"
        await editor.check(queued, cancel: true) { true }
        XCTAssertEqual(editor.items.first?.phase, .cancelled)
        XCTAssertEqual(cli.calls, ["read", "send"] + Array(repeating: "status", count: steps) + ["cancel"])
        XCTAssertTrue(cli.outgoing.allSatisfy { $0["request_id"] as? String == queued.id })
    }

    func testCheckOrDismissAnUnconfirmedReplyAfterRelaunchBeforeSending() async throws {
        for result in ["queued", "submitted", "cancelled", "refused", "expired", "dismiss"] {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: file) }
            let id = String(repeating: "c", count: 32)
            let cli = CLI()
            XCTAssertTrue(SessionReplyKeys(file: file).add(.init(subject: subject, request_id: id)))
            let editor = SessionInput(subject: subject, receipts: SessionReplyKeys(file: file), run: cli.run)
            let earlier = try XCTUnwrap(editor.items.first)
            XCTAssertNil(editor.followUp(in: .working))
            XCTAssertFalse(editor.checksStatus(of: earlier))
            editor.draft = "Continue reviewing"
            await editor.read { true }
            XCTAssertNil(editor.intent, "After a restart the previous text is unavailable for comparison")
            // A claimed turn cannot return to the queue, expire, or be cancelled.
            cli.loseReply = ["queued", "cancelled", "expired"].contains(result)
            cli.phase = "outcome_unknown"
            await editor.check(earlier) { true }
            cli.loseReply = false
            XCTAssertFalse(editor.canSubmit)
            if result == "dismiss" {
                editor.dismiss(earlier)
                XCTAssertTrue(editor.items.isEmpty)
            } else {
                cli.phase = result
                await editor.check(earlier) { true }
                XCTAssertEqual(editor.items.first?.phase.rawValue, result)
            }
            XCTAssertEqual(editor.draft, "Continue reviewing")
            XCTAssertEqual(editor.intent?.timing, result == "queued" ? .queue : .reply)
            XCTAssertEqual(SessionReplyKeys(file: file).pending[subject], result == "queued" ? [id] : nil)
            XCTAssertEqual(cli.calls, result == "dismiss" ? ["read", "status"] : ["read", "status", "status"])
        }
    }

    func testRecoverOnlyKeysBeforeDeliveryAndRecheckOnDemand() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let mount = SessionApprovalMount(subject: subject, pid: 21)
        let cli = CLI()
        let editor = SessionInputs(file: file, run: cli.run).editor(mount)
        await editor.read { true }
        editor.draft = "Keep this text in memory"
        cli.hold = { XCTAssertTrue(FileManager.default.fileExists(atPath: file.path)) }
        await editor.send(try XCTUnwrap(editor.intent)) { true }
        cli.hold = nil
        let sent = try XCTUnwrap(editor.items.first)
        let stored = try Data(contentsOf: file)
        let keys = try XCTUnwrap(JSONSerialization.jsonObject(with: stored) as? [[String: Any]])
        XCTAssertEqual(keys.count, 1)
        let persisted = try XCTUnwrap(keys.first?["subject"] as? [String: Any])
        XCTAssertEqual(Set(persisted.keys), ["host_id", "task_id", "session_id", "created_at_secs"])
        XCTAssertEqual(Set(try XCTUnwrap(keys.first).keys), ["request_id", "subject"])
        XCTAssertFalse(String(decoding: stored, as: UTF8.self).contains(sent.text))
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        let next = SessionInputs(file: file, run: cli.run)
        XCTAssertTrue(next.hasReceipts(mount))
        let other = SessionApprovalSubject(hostID: "other", taskID: subject.taskID, createdAtSecs: 17, sessionID: "wrapper-1")
        XCTAssertTrue(next.editor(.init(subject: other, pid: 21)).items.isEmpty)
        let resumed = next.editor(mount)
        let old = try XCTUnwrap(resumed.items.first)
        XCTAssertEqual(old.id, sent.id)
        XCTAssertTrue(old.text.isEmpty)
        XCTAssertEqual(old.phase, .unknown)
        XCTAssertNil(resumed.followUp(in: .idle))
        await resumed.check(old) { false }
        await resumed.check(old, cancel: true) { true }
        XCTAssertEqual(cli.calls, ["read", "send"])
        await resumed.check(old) { true }
        let confirmed = try XCTUnwrap(resumed.items.first)
        XCTAssertEqual(confirmed.phase, .queued)
        cli.phase = "cancelled"
        await resumed.check(confirmed, cancel: true) { true }
        XCTAssertEqual(cli.calls, ["read", "send", "status", "cancel"])
        XCTAssertTrue(cli.outgoing.allSatisfy { $0["request_id"] as? String == sent.id })
        XCTAssertFalse(SessionInputs(file: file, run: cli.run).hasReceipts(mount))
    }

    func testCappedListRestoresOnlyTheDraftForTheSameLiveSession() async throws {
        let cli = CLI()
        let mount = SessionApprovalMount(subject: subject, pid: 21)
        let text = "Check  the smaller folder"
        func task(_ id: String, at time: UInt64, pid: UInt32 = 21, state: TaskState = .working) -> TaskRecord {
            TaskRecord(id: id, prompt: "", title: "", provider: .codex, cwd: "/fixture", project: "fixture",
                rexSession: "", sessionId: id == subject.taskID ? subject.sessionID : id,
                pid: pid, state: state, headline: "", createdAtSecs: 17, updatedAtSecs: time, hostId: "desk")
        }
        let newer = (0..<PoolState.maxTrackedTasks).map { task("other-\($0)", at: 20) }
        enum Visit: CaseIterable { case same, replaced, finished, revoked, disconnected, removed }
        for visit in Visit.allCases {
            let inputs = SessionInputs(run: cli.run)
            var state = PoolState()
            state.connection = .connected(hasInitialSnapshot: true)
            state.hosts = [.init(hostId: "desk", name: "desk", online: true, lastSeenSecs: 18,
                                 projectCount: 1, activeTasks: 101)]
            state.tasks = [task(subject.taskID, at: 18)]
            let first = inputs.editor(mount)
            first.draft = text
            await first.read { true }
            let stale = try XCTUnwrap(first.intent)
            inputs.expanded = mount
            PoolReducer.setTasks(state: &state, tasks: visit == .removed ? [] : newer + state.tasks)
            XCTAssertFalse(state.tasks.contains { $0.id == subject.taskID })
            inputs.retainActive(in: state)
            XCTAssertNil(inputs.expanded)
            XCTAssertNil(first.intent)
            switch visit {
            case .replaced: state.tasks = [task(subject.taskID, at: 21, pid: 22)]
            case .finished: state.tasks = [task(subject.taskID, at: 21, state: .exited)]
            case .revoked: state.subscriptionRequired = true
            case .disconnected: inputs.invalidate()
            case .same: state.tasks.removeLast()
            case .removed: break
            }
            inputs.retainActive(in: state)
            state.subscriptionRequired = false
            state.tasks = [task(subject.taskID, at: 22)]
            inputs.retainActive(in: state)
            let restored = inputs.editor(mount)
            XCTAssertEqual(restored.draft, visit == .same ? text : "", "\(visit)")
            XCTAssertNil(restored.intent)
            await restored.send(stale) { true }
            XCTAssertTrue(cli.outgoing.isEmpty)
            if visit == .same {
                await restored.read { true }
                XCTAssertNotNil(restored.intent)
                await restored.send(stale) { true }
                XCTAssertTrue(cli.outgoing.isEmpty)
            }
        }
    }

    func testDisplacedDraftWaitsForItsMatchingReceipt() async throws {
        for result in ["expired", "submitted"] {
            try await checkDisplacedDraft(result: result)
        }
    }

    private func checkDisplacedDraft(result: String) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let cli = CLI()
        cli.idle = false
        cli.loseReply = true
        let inputs = SessionInputs(file: file, run: cli.run)
        let mount = SessionApprovalMount(subject: subject, pid: 21)
        let editor = inputs.editor(mount)
        await editor.read { true }
        editor.draft = "Review  the output"
        await editor.send(try XCTUnwrap(editor.intent)) { true }
        let pending = try XCTUnwrap(editor.items.first)
        editor.draft = pending.text
        let saved = try Data(contentsOf: file)
        var state = PoolState()
        func task(_ id: String) -> TaskRecord {
            TaskRecord(id: id, prompt: "", title: "", provider: .codex, cwd: "/fixture", project: "fixture",
                rexSession: "", sessionId: id == subject.taskID ? subject.sessionID : id,
                pid: 21, state: .working, headline: "", createdAtSecs: 17, updatedAtSecs: 20, hostId: "desk")
        }
        for _ in 0..<2 {
            state.tasks = (0..<PoolState.maxTrackedTasks).map { task("other-\($0)") }
            inputs.retainActive(in: state)
            state.tasks = [task(subject.taskID)]
            inputs.retainActive(in: state)
        }
        let restored = inputs.editor(mount)
        await restored.read { true }
        XCTAssertEqual(restored.draft, pending.text)
        XCTAssertNil(restored.intent)
        let receipt = try XCTUnwrap(restored.items.first)
        XCTAssertEqual(receipt.id, pending.id)
        await restored.check(receipt) { true }
        XCTAssertNil(restored.intent)
        XCTAssertEqual(try Data(contentsOf: file), saved)
        cli.loseReply = false
        cli.phase = result
        await restored.check(receipt) { true }
        XCTAssertEqual(restored.items.first?.phase.rawValue, result)
        XCTAssertNil(restored.submittedReplyID, "A displaced receipt can confirm delivery without echoing a fresh message")
        XCTAssertNotNil(restored.intent)
        XCTAssertEqual(cli.calls, ["read", "send", "read", "status", "status"])
    }

    func testASessionOutsideTheGridRetainsItsPendingReceipt() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let mount = SessionApprovalMount(subject: subject, pid: 21)
        let cli = CLI()
        let inputs = SessionInputs(file: file, run: cli.run)
        let editor = inputs.editor(mount)
        await editor.read { true }
        editor.draft = "Keep the queued turn"
        await editor.send(try XCTUnwrap(editor.intent)) { true }
        let sent = try XCTUnwrap(editor.items.first)
        func task(_ id: String, at time: UInt64, state: TaskState = .working) -> TaskRecord {
            TaskRecord(id: id, prompt: "", title: "", provider: .codex, cwd: "/fixture",
                project: "fixture", rexSession: "", sessionId: id == subject.taskID ? subject.sessionID : id,
                pid: 21, state: state, headline: "", createdAtSecs: 17, updatedAtSecs: time, hostId: "desk")
        }
        var state = PoolState()
        state.connection = .connected(hasInitialSnapshot: true)
        state.hosts = [.init(hostId: "desk", name: "desk", online: true, lastSeenSecs: 18, projectCount: 1, activeTasks: 101)]
        let newer = (0..<PoolState.maxTrackedTasks).map { task("other-\($0)", at: 20) }
        state.tasks = PoolReducer.sortAndCapTasks(newer + [task(subject.taskID, at: 18)])
        XCTAssertFalse(state.tasks.contains { $0.id == subject.taskID })
        inputs.retainActive(in: state)
        state.tasks.removeLast()
        state.tasks.append(task(subject.taskID, at: 21, state: .unknown("provider-state")))
        inputs.retainActive(in: state)
        state.tasks.removeLast()
        inputs.retainActive(in: state)
        let reopened = SessionInputs(file: file, run: cli.run)
        state.tasks.append(task(subject.taskID, at: 22))
        reopened.retainActive(in: state)
        XCTAssertEqual(reopened.editor(mount).items.map(\.id), [sent.id])
        XCTAssertEqual(cli.calls, ["read", "send"])
        state.tasks[state.tasks.count - 1] = task(subject.taskID, at: 23, state: .exited)
        reopened.retainActive(in: state)
        XCTAssertFalse(SessionInputs(file: file, run: cli.run).hasReceipts(mount))
    }

    func testDamagedReceiptFileKeepsDraftAndPreventsUnrecoverableSubmission() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let bad = Data("bad data".utf8)
        try bad.write(to: file)
        let cli = CLI()
        let editor = SessionInputs(file: file, run: cli.run).editor(.init(subject: subject, pid: 21))
        editor.draft = "Keep the draft"
        await editor.read { true }
        await editor.send(try XCTUnwrap(editor.intent)) { true }
        XCTAssertEqual(cli.calls, ["read"])
        XCTAssertEqual(editor.draft, "Keep the draft")
        XCTAssertTrue(editor.items.isEmpty)
        XCTAssertEqual(try Data(contentsOf: file), bad)
    }

    func testMissionPassHasNoSessionInputTarget() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PoolStore(session: URLSession(configuration: .ephemeral),
            environment: ["VAPOR_DAEMON_URL": "http://127.0.0.1:1", "VAPOR_MAC_LOG_PATH": root.appendingPathComponent("log").path,
                          "VAPOR_MAC_STATE_PATH": root.appendingPathComponent("state").path],
            loadCloudToken: { nil }, connectionModeOverride: .local(.defaultLocal), locateRex: { nil })
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.state.hosts = [.init(hostId: "desk", name: "desk", online: true, lastSeenSecs: 18, projectCount: 1, activeTasks: 1)]
        store.sessionsLoaded = true
        store.daemonFeatures = .init(version: "fixture", features: [SessionApprovalMount.feature, SessionInput.feature], host: "desk")
        let pass = "mission-" + String(repeating: "a", count: 32)
        for (id, wrapper, allowed) in [(pass, pass, false), ("task-3", pass, false), (pass, "wrapper", false),
                                       ("mission-not-a-pass", "wrapper", true)] {
            let task = TaskRecord(id: id, prompt: "", title: "", provider: .codex, cwd: "/fixture",
                project: "fixture", rexSession: "", sessionId: wrapper, pid: 21, state: .working, headline: "",
                createdAtSecs: 17, updatedAtSecs: 18, hostId: "desk")
            store.state.tasks = [task]
            for listed in [false, true] {
                XCTAssertEqual(store.inputMount(task, listed: listed) != nil, allowed)
            }
        }
    }
}
