// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporSpeechCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// How the app went, as the XPC service's core records it: a quit after its `goodbye`, a loss
/// otherwise; the identity its `welcome` names; the session item it keeps; the user-switch
/// pause the app may send; and the later reattach's `attach`, which it refuses.
final class SpeechServiceDepartureTests: XCTestCase {
    private let a = SpeechConnectionId(1), b = SpeechConnectionId(2)
    private let identity = SpeechServiceIdentity(host: .xpc, dataRoot: "/Users/test/Library/Application Support/Vapor/Recordings",
                                                 executable: "/Applications/Vapor.app/Contents/XPCServices/VaporSpeech.xpc/Contents/MacOS/VaporSpeech",
                                                 auditSession: 100_008)

    private func make(_ recorder: StubRecorder, clock: StubServiceClock = StubServiceClock(),
                      store: SessionSecretStore = InMemorySessionSecretStore()) -> SpeechServiceCore {
        var secrets = SeededGenerator(state: 43)
        return SpeechServiceCore(launch: .xpc(build: "42"), recorder: recorder, clock: clock,
                                 makeSecret: { SpeechSessionSecret.mint(using: &secrets) }, identity: identity, sessionStore: store)
    }

    private func say(_ core: SpeechServiceCore, _ id: SpeechConnectionId, _ request: SpeechAppRequest) -> [SpeechServiceOutput] {
        core.received(id, line: Array(SpeechWire.encode(request).dropLast()))
    }

    /// The app connected and recording, at `id`.
    private func recording(_ core: SpeechServiceCore, _ id: SpeechConnectionId = SpeechConnectionId(1), recording: String = "rec_01JQUIT") {
        XCTAssertEqual(core.connected(id), [])
        _ = say(core, id, .hello(version: 1, capability: nil, build: "42"))
        _ = say(core, id, .start(request: 1, recording: recording, mode: .meeting))
    }

    private static func lost(_ cause: AppGoneCause) -> AppDeparture { .lost(cause: cause, host: .xpc, serviceBuild: "42") }

    // MARK: Goodbye

    func testAGoodbyeMakesTheAppsGoingAQuit() {
        let recorder = StubRecorder()
        let core = make(recorder)
        recording(core)
        guard case .send(a, .state(0, let status?))? = say(core, a, .goodbye(request: 0)).first else { return XCTFail("no answer") }
        XCTAssertEqual(status.phase, .listening, "a goodbye changes nothing by itself")
        XCTAssertEqual(core.disconnected(a), [.departed(.quit, recording: "rec_01JQUIT"), .exit(.appGone)])
        XCTAssertEqual(recorder.departures, [.quit])
        XCTAssertEqual(recorder.status?.reason, .vaporQuit)
    }

    func testAGoodbyeThenTerminationIsAQuitToo() {
        let recorder = StubRecorder()
        let core = make(recorder)
        recording(core)
        _ = say(core, a, .goodbye(request: 0))
        XCTAssertEqual(core.terminate(.terminationImminent).first, .departed(.quit, recording: "rec_01JQUIT"))
        XCTAssertEqual(recorder.departures, [.quit])
    }

    /// A goodbye stands only until the app asks for anything else, and for 5 s.
    func testAGoodbyeLapsesWithALaterRequestOrAfterFiveSeconds() {
        let recorder = StubRecorder()
        let core = make(recorder)
        recording(core)
        _ = say(core, a, .goodbye(request: 0))
        _ = say(core, a, .status(request: 2))
        XCTAssertEqual(core.disconnected(a).first, .departed(Self.lost(.invalidated), recording: "rec_01JQUIT"))
        XCTAssertEqual(recorder.status?.reason, .vaporQuitUnexpectedly)

        let clock = StubServiceClock()
        let late = StubRecorder()
        let other = make(late, clock: clock)
        recording(other)
        _ = say(other, a, .goodbye(request: 0))
        clock.advance(SpeechServiceCore.goodbyeMs - 1)
        _ = other.tick()
        clock.advance(1)
        XCTAssertEqual(other.terminate().first, .departed(Self.lost(.terminated), recording: "rec_01JQUIT"))
        XCTAssertEqual(late.departures, [Self.lost(.terminated)])
    }

    /// Without a goodbye, each of the three events is a loss with its own cause, and only the
    /// first counts.
    func testEachEventWithoutAGoodbyeIsALossWithItsCause() {
        for (cause, end) in [(AppGoneCause.invalidated, { (core: SpeechServiceCore) in core.disconnected(SpeechConnectionId(1)) }),
                             (.terminated, { $0.terminate() }), (.terminationImminent, { $0.terminate(.terminationImminent) })] {
            let recorder = StubRecorder()
            let core = make(recorder)
            recording(core)
            XCTAssertEqual(end(core).first, .departed(Self.lost(cause), recording: "rec_01JQUIT"), cause.rawValue)
            XCTAssertEqual(core.terminate(), [], "the second event finds the service gone")
            XCTAssertEqual(core.disconnected(a), [])
            XCTAssertEqual(recorder.departures, [Self.lost(cause)])
            XCTAssertEqual(recorder.status?.reason, cause == .invalidated ? .vaporQuitUnexpectedly : .serviceStopped, cause.rawValue)
        }
    }

    /// A goodbye on a connection that is not the app's is not served, so it cannot make a
    /// loss look like a quit.
    func testOnlyTheAppsGoodbyeCounts() {
        let recorder = StubRecorder()
        let core = make(recorder)
        recording(core)
        XCTAssertEqual(core.connected(b), [])
        XCTAssertEqual(say(core, b, .goodbye(request: 0)), [.close(b)])
        XCTAssertEqual(core.disconnected(a).first, .departed(Self.lost(.invalidated), recording: "rec_01JQUIT"))
    }

    // MARK: The user switch

    func testTheAppMayPauseForAUserSwitchOnce() {
        let recorder = StubRecorder()
        let core = make(recorder)
        recording(core)
        guard case .send(a, .state(0, let status?))? = say(core, a, .pause(request: 0, reason: .sessionSwitched)).first else {
            return XCTFail("not paused")
        }
        XCTAssertEqual(status.reason, .sessionSwitched)
        XCTAssertEqual(say(core, a, .pause(request: 0, reason: .sessionSwitched)), [.send(a, .refused(request: 0, code: .notListening))],
                       "the second finds it paused")
        XCTAssertEqual(recorder.calls, ["start", "pause:sessionSwitched", "pause:sessionSwitched"])
    }

    // MARK: Identity and the reattach fields

    func testTheWelcomeNamesTheServicesIdentity() {
        let core = make(StubRecorder())
        XCTAssertEqual(core.connected(a), [])
        guard case .send(a, .welcome(1, _, nil, "42", let named?))? = say(core, a, .hello(version: 1, capability: nil, build: "42")).first else {
            return XCTFail("no identity")
        }
        XCTAssertEqual(named, identity)
        XCTAssertNil(SpeechServiceIdentity.check(named, dataRoot: identity.dataRoot, executable: identity.executable,
                                                 auditSession: identity.auditSession))
    }

    func testAnAttachWithTheReattachFieldsIsRefused() {
        let recorder = StubRecorder()
        let core = make(recorder)
        recording(core)
        XCTAssertEqual(core.connected(b), [])
        let attach = SpeechAppRequest.attach(version: 1, session: String(repeating: "A", count: 43) + "=", recording: "rec_01JQUIT",
                                             agentInstance: String(repeating: "a", count: 32), build: "42")
        XCTAssertEqual(say(core, b, attach), [.close(b)])
        XCTAssertEqual(core.refusedAttaches, 1)
        XCTAssertEqual(core.appConnection, a)
    }

    // MARK: The session item

    func testTheSessionItemFollowsTheSessionAndGoesWithTheService() throws {
        let store = InMemorySessionSecretStore()
        let core = make(StubRecorder(), store: store)
        XCTAssertNil(try store.read())
        XCTAssertEqual(core.connected(a), [])
        _ = say(core, a, .hello(version: 1, capability: nil, build: "42"))
        let first = try XCTUnwrap(try store.read())
        XCTAssertEqual(first.build, "42")
        XCTAssertEqual(first.recording, "")
        XCTAssertEqual(first.instance, [UInt8](repeating: 0, count: 16))
        _ = say(core, a, .start(request: 1, recording: "rec_01JITEM", mode: .prompt))
        XCTAssertEqual(try store.read()?.recording, "rec_01JITEM")
        _ = core.disconnected(a)
        XCTAssertNil(try store.read(), "the item goes with the service")
    }

    func testTheStoredSecretsBytesAreZeroWhenRewrittenAndAfterTheExit() throws {
        let store = InMemorySessionSecretStore()
        let core = make(StubRecorder(), store: store)
        XCTAssertEqual(core.connected(a), [])
        _ = say(core, a, .hello(version: 1, capability: nil, build: "42"))
        // A copy of the item shares the stored secret's one buffer, so it reads what the store holds.
        let first = try XCTUnwrap(try store.read())
        XCTAssertFalse(first.heldSecretBytes.allSatisfy { $0 == 0 })
        _ = say(core, a, .start(request: 1, recording: "rec_01JWIPE", mode: .prompt))
        XCTAssertTrue(first.heldSecretBytes.allSatisfy { $0 == 0 }, "the old item is zeroed when the new one is written")
        XCTAssertEqual(first.heldSecretBytes.count, SpeechSessionSecret.byteCount)
        let second = try XCTUnwrap(try store.read())
        XCTAssertEqual(second.recording, "rec_01JWIPE")
        XCTAssertFalse(second.heldSecretBytes.allSatisfy { $0 == 0 })
        _ = core.disconnected(a)
        XCTAssertTrue(second.heldSecretBytes.allSatisfy { $0 == 0 }, "the exit zeroes the stored secret's bytes")
        XCTAssertNil(try store.read())
    }
}

/// The session item's fixed layout and the store.
final class SessionItemTests: XCTestCase {
    private func secret(_ seed: UInt64) -> SpeechSessionSecret {
        var generator = SeededGenerator(state: seed)
        return SpeechSessionSecret.mint(using: &generator)
    }

    func testTheLayoutIsFixedAndRoundTrips() throws {
        let secret = secret(7)
        let item = try XCTUnwrap(SessionItem(secret: secret, recording: "rec_01JLAYOUT", build: "48.1"))
        let bytes = item.bytes
        XCTAssertEqual(bytes.count, 127)
        XCTAssertEqual(SessionItem.byteCount, 127)
        XCTAssertEqual(bytes[0], 1, "the format byte comes first")
        XCTAssertEqual(Array(bytes[1...32]), secret.bytes)
        XCTAssertEqual(bytes[33], UInt8("rec_01JLAYOUT".utf8.count))
        XCTAssertEqual(Array(bytes[34..<(34 + 13)]), Array("rec_01JLAYOUT".utf8))
        XCTAssertTrue(bytes[(34 + 13)..<78].allSatisfy { $0 == 0 })
        XCTAssertEqual(Array(bytes[78..<94]), [UInt8](repeating: 0, count: 16), "the XPC service's instance is all zero")
        XCTAssertEqual(bytes[94], 4)
        XCTAssertEqual(Array(bytes[95..<99]), Array("48.1".utf8))
        XCTAssertEqual(SessionItem(bytes: bytes), item)
        for broken in [Array(bytes.dropLast()), [2] + bytes.dropFirst(), { var b = bytes; b[33] = 45; return b }(),
                       { var b = bytes; b[77] = 1; return b }(), { var b = bytes; b[126] = 0x41; return b }()] {
            XCTAssertNil(SessionItem(bytes: broken))
        }
        XCTAssertNil(SessionItem(secret: secret, recording: "not a recording", build: "48"))
        XCTAssertNil(SessionItem(secret: secret, recording: "", build: ""))
        XCTAssertNil(SessionItem(secret: secret, recording: "", instance: [1], build: "48"))
    }

    func testNoSecretIsPrinted() throws {
        let secret = secret(9)
        let item = try XCTUnwrap(SessionItem(secret: secret, recording: "rec_01JPRINT", build: "48"))
        var dumped = ""
        dump(item, to: &dumped)
        for text in ["\(item)", String(describing: item), String(reflecting: item), dumped] {
            XCTAssertFalse(text.contains(secret.wireText), text)
            XCTAssertTrue(text.contains("redacted"), text)
        }
        XCTAssertTrue(Mirror(reflecting: item).children.isEmpty)
    }

    func testTheMemoryStoreWritesReadsAndDeletes() throws {
        let store = InMemorySessionSecretStore()
        let item = try XCTUnwrap(SessionItem(secret: secret(11), recording: "", build: "48"))
        try store.write(item)
        XCTAssertEqual(try store.read(), item)
        try store.delete()
        XCTAssertNil(try store.read())
        XCTAssertTrue(item.heldSecretBytes.allSatisfy { $0 == 0 }, "the deleted item is zeroed")
        let next = try XCTUnwrap(SessionItem(secret: secret(12), recording: "", build: "48"))
        let later = try XCTUnwrap(SessionItem(secret: secret(14), recording: "", build: "48"))
        try store.write(next)
        try store.write(later)
        XCTAssertTrue(next.heldSecretBytes.allSatisfy { $0 == 0 }, "the replaced item is zeroed")
        XCTAssertFalse(later.heldSecretBytes.allSatisfy { $0 == 0 })
    }

    func testAWipeZeroesTheOneBufferEveryCopyShares() throws {
        let secret = secret(13)
        var item = try XCTUnwrap(SessionItem(secret: secret, recording: "", build: "48"))
        let copy = item
        XCTAssertEqual(copy.heldSecretBytes, secret.bytes)
        XCTAssertTrue(copy.secret.matches(secret))
        item.wipe()
        XCTAssertEqual(copy.heldSecretBytes, [UInt8](repeating: 0, count: 32), "the copy's bytes are the same bytes")
        XCTAssertTrue(item.isWiped)
        XCTAssertFalse(item.secret.matches(secret))
        XCTAssertFalse(item.secret.matches(SpeechSessionSecret(bytes: [UInt8](repeating: 0, count: 32))!), "a wiped secret matches nothing")
        XCTAssertNotEqual(item, item)
        XCTAssertEqual(secret.bytes.count, 32, "the secret it was made from keeps its own bytes")
        XCTAssertTrue(secret.matches(secret))
    }
}

/// The data root comes from the password database only, and the app's check of a `welcome`.
final class SpeechServiceIdentityTests: XCTestCase {
    func testTheDataRootComesFromTheGivenHomeWhateverTheEnvironmentHolds() {
        let lookup: (uid_t) -> String? = { $0 == 501 ? "/Users/someone/" : nil }
        XCTAssertEqual(SpeechDataRoot.path(uid: 501, lookup: lookup), "/Users/someone/Library/Application Support/Vapor/Recordings")
        XCTAssertNil(SpeechDataRoot.path(uid: 502, lookup: lookup))
        XCTAssertNil(SpeechDataRoot.path(uid: 501, lookup: { _ in "relative/home" }))
        XCTAssertNil(SpeechDataRoot.path(uid: 501, lookup: { _ in "/" + String(repeating: "h", count: 1_024) }))
        XCTAssertEqual(SpeechDataRoot.path(uid: 501, lookup: { _ in "/" }), "/Library/Application Support/Vapor/Recordings")
        XCTAssertNotNil(SpeechDataRoot.passwordHome(getuid()), "this user has a home in the password database")
    }

    func testTheAppsCheckPassesOnlyOnEqualValues() {
        let named = SpeechServiceIdentity(host: .xpc, dataRoot: "/d", executable: "/e", auditSession: 7)
        XCTAssertNil(SpeechServiceIdentity.check(named, dataRoot: "/d", executable: "/e", auditSession: 7))
        XCTAssertEqual(SpeechServiceIdentity.check(nil, dataRoot: "/d", executable: "/e", auditSession: 7), .missing)
        XCTAssertEqual(SpeechServiceIdentity.check(named, dataRoot: "/other", executable: "/e", auditSession: 7), .dataRoot)
        XCTAssertEqual(SpeechServiceIdentity.check(named, dataRoot: "/d", executable: "/other", auditSession: 7), .executable)
        XCTAssertEqual(SpeechServiceIdentity.check(named, dataRoot: "/d", executable: "/e", auditSession: 8), .auditSession)
        var agent = named
        agent.host = .agent
        XCTAssertEqual(SpeechServiceIdentity.check(agent, dataRoot: "/d", executable: "/e", auditSession: 7), .host)
        agent.host = .xpc
        agent.agentInstance = String(repeating: "0", count: 32)
        XCTAssertEqual(SpeechServiceIdentity.check(agent, dataRoot: "/d", executable: "/e", auditSession: 7), .host)
    }
}
