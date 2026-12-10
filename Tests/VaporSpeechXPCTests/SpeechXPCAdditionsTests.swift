// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Darwin
import Foundation
import XCTest
import XPC
@testable import VaporSpeechCore
@testable import VaporSpeechXPC
@testable import VaporSpeech

/// Over an anonymous listener in this process: the app's goodbye answered as an XPC reply, the
/// `welcome`'s identity and the client's check of it, and the service's start-up turning core
/// dumps off. No launchd, no bundle, no microphone.
final class SpeechXPCAdditionsTests: XCTestCase {
    /// What a client saw, in order.
    private final class ClientEvents: @unchecked Sendable {
        private let lock = NSLock()
        private let arrived = DispatchSemaphore(value: 0)
        private var events: [SpeechXPCClient.Event] = []

        func take(_ event: SpeechXPCClient.Event) {
            lock.lock()
            events.append(event)
            lock.unlock()
            arrived.signal()
        }

        func next(timeout: Double = 2) -> SpeechXPCClient.Event? {
            guard arrived.wait(timeout: .now() + timeout) == .success else { return nil }
            lock.lock()
            defer { lock.unlock() }
            return events.removeFirst()
        }
    }

    private func client(_ rig: ServiceRig, expected: SpeechServiceIdentity?? = nil, user: uid_t = geteuid()) -> (SpeechXPCClient, ClientEvents) {
        let events = ClientEvents()
        let client = SpeechXPCClient(connection: xpc_connection_create_from_endpoint(rig.endpoint), requirement: ServiceRig.selfRequirement,
                                     build: "7", queue: DispatchQueue(label: "test.client"), expected: expected, user: user) { events.take($0) }
        return (client, events)
    }

    func testAGoodbyeIsAnsweredAsAReplyAndTheEndIsAQuit() {
        let rig = ServiceRig()
        let (client, events) = client(rig)
        XCTAssertTrue(client.start())
        guard case .reply(.welcome)? = events.next() else { return XCTFail("no welcome") }
        client.send(.start(request: 1, recording: "rec_01JBYE", mode: .prompt))
        guard case .reply(.state(1, _))? = events.next() else { return XCTFail("no state") }
        XCTAssertTrue(client.goodbye(request: 0), "the service answered within the wait")
        client.cancel()
        XCTAssertEqual(rig.exit(), .appGone)
        rig.onQueue {
            XCTAssertEqual(rig.recorder.departures, [.quit])
            XCTAssertEqual(rig.recorder.status?.reason, .vaporQuit)
        }
    }

    /// With no service to answer, the goodbye's wait ends at its limit.
    func testAGoodbyeNobodyAnswersEndsAtItsLimit() {
        let queue = DispatchQueue(label: "test.silent")
        let listener = xpc_connection_create(nil, queue)
        xpc_connection_set_event_handler(listener) { peer in
            guard xpc_get_type(peer) == XPC_TYPE_CONNECTION else { return }
            xpc_connection_set_event_handler(peer) { _ in }
            xpc_connection_activate(peer)
        }
        xpc_connection_activate(listener)
        defer { xpc_connection_cancel(listener) }
        let client = SpeechXPCClient(connection: xpc_connection_create_from_endpoint(xpc_endpoint_create(listener)),
                                     requirement: ServiceRig.selfRequirement, build: "7", queue: DispatchQueue(label: "test.silent.client")) { _ in }
        XCTAssertTrue(client.start())
        let started = Date()
        XCTAssertFalse(client.goodbye(request: 0, timeout: .milliseconds(150)))
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)
        client.cancel()
    }

    /// A goodbye to a connection that is already gone ends at its error, not at the limit.
    func testAGoodbyeToAGoneConnectionEndsAtOnce() {
        let rig = ServiceRig()
        let (client, events) = client(rig)
        XCTAssertTrue(client.start())
        guard case .reply(.welcome)? = events.next() else { return XCTFail("no welcome") }
        client.cancel()
        let started = Date()
        XCTAssertFalse(client.goodbye(request: 0, timeout: .seconds(5)), "an error is not an answer")
        XCTAssertLessThan(Date().timeIntervalSince(started), 1, "the wait ended at the error")
        XCTAssertEqual(rig.exit(), .appGone)
    }

    func testTheWelcomeNamesTheServiceAndTheClientChecksIt() throws {
        let named = try XCTUnwrap(SpeechProcessIdentity.service(), "this process can name itself")
        XCTAssertEqual(named.host, .xpc)
        XCTAssertNil(named.agentInstance)
        let rig = ServiceRig(identity: named)
        let (passing, events) = client(rig, expected: .some(named))
        XCTAssertTrue(passing.start())
        guard case .reply(.welcome(1, _, nil, "7", let identity?))? = events.next() else { return XCTFail("no identity") }
        XCTAssertEqual(identity, named)
        passing.cancel()
        XCTAssertEqual(rig.exit(), .appGone)

        var other = named
        other.executable = "/elsewhere/VaporSpeech"
        for (expected, mismatch) in [(Optional(other), SpeechServiceIdentity.Mismatch.executable), (nil, .missing)] {
            let rig = ServiceRig(identity: named)
            let (refusing, events) = client(rig, expected: .some(expected))
            XCTAssertTrue(refusing.start())
            XCTAssertEqual(events.next(), .wrongService(mismatch))
        }
        let quiet = ServiceRig()
        let (missing, missingEvents) = client(quiet, expected: .some(named))
        XCTAssertTrue(missing.start())
        XCTAssertEqual(missingEvents.next(), .wrongService(.missing), "a welcome that names no identity is refused")
    }

    /// A welcome that names what the app expects still fails when the kernel says the
    /// connection's other end is in another audit session or runs as another user.
    func testTheClientAlsoChecksWhatTheKernelSaysOfThePeer() throws {
        let real = try XCTUnwrap(SpeechProcessIdentity.service())
        var claimed = real
        claimed.auditSession = real.auditSession == 1 ? 2 : 1
        let lying = ServiceRig(identity: claimed)
        let (refusing, events) = client(lying, expected: .some(claimed))
        XCTAssertTrue(refusing.start())
        XCTAssertEqual(events.next(), .wrongService(.peerAuditSession), "the service named the session the app expected, but is not in it")
        XCTAssertEqual(lying.exit(), .appGone)

        let other = ServiceRig(identity: real)
        let (otherUser, otherEvents) = client(other, expected: .some(real), user: geteuid() &+ 1)
        XCTAssertTrue(otherUser.start())
        XCTAssertEqual(otherEvents.next(), .wrongService(.peerUser))
        XCTAssertEqual(other.exit(), .appGone)
    }

    func testTheIdentityIsResolvedTheSameWayOnBothSides() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("speech-identity-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let bundle = folder.appendingPathComponent("Vapor.app")
        let executable = bundle.appendingPathComponent(SpeechProcessIdentity.serviceExecutableInApp)
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.createFile(atPath: executable.path, contents: Data()))
        let link = folder.appendingPathComponent("Linked.app")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: bundle)
        let expected = try XCTUnwrap(SpeechProcessIdentity.expectedService(bundlePath: link.path + "/"))
        XCTAssertEqual(expected.executable, SpeechProcessIdentity.realPath(executable.path), "links resolved")
        XCTAssertFalse(expected.executable.contains("Linked.app"))
        XCTAssertNil(SpeechProcessIdentity.expectedService(bundlePath: folder.appendingPathComponent("Missing.app").path))
        let named = try XCTUnwrap(SpeechProcessIdentity.service())
        XCTAssertEqual(expected.dataRoot, named.dataRoot)
        XCTAssertEqual(expected.auditSession, named.auditSession)
        XCTAssertEqual(named.executable, SpeechProcessIdentity.realPath(try XCTUnwrap(Bundle.main.executablePath)))
    }

    func testTheServicesStartUpTurnsCoreDumpsOff() {
        XCTAssertTrue(disableCoreDumps())
        var limit = rlimit()
        XCTAssertEqual(getrlimit(RLIMIT_CORE, &limit), 0)
        XCTAssertEqual(limit.rlim_cur, 0)
        XCTAssertEqual(limit.rlim_max, 0)
    }
}
