// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

#if compiler(>=6.2) && canImport(Network) && canImport(CryptoKit)
import Foundation
import XCTest
@testable import VaporTabLink

final class NearbyHistoryTests: XCTestCase {
    // spec[verify digest.sealed+2] spec[verify session.content.relay-opt-in]
    func testOriginalReplyNeverSharesAnImageOrSummaryKey() throws {
        let binding = random32()
        let now = Date(timeIntervalSince1970: 333)
        let reply = try HistoryInvitation(binding: binding, now: now, mode: .turnReply)
        XCTAssertTrue(reply.code.hasPrefix("vapor-history-v3:"))
        let phone = try HistoryInvitation(binding: binding, now: now, code: reply.code, mode: .turnReply)
        XCTAssertEqual(try phone.remaining(.viewer, now: now.addingTimeInterval(119)), .seconds(1))
        XCTAssertThrowsError(try phone.remaining(.viewer, now: now.addingTimeInterval(120)))
        let challenge = random32()
        let sealed = try reply.keys(challenge: challenge).reply.seal(Data([42]), sequence: 1, header: Data())
        for mode in [HistoryInvitation.Mode.summaries, .turnPNG] {
            XCTAssertThrowsError(try HistoryInvitation(binding: binding, now: now, code: reply.code, mode: mode))
            let altered = reply.code.replacingOccurrences(of: reply.mode.prefix, with: mode.prefix)
            let other = try HistoryInvitation(binding: binding, now: now, code: altered, mode: mode)
            XCTAssertNotEqual(reply.transport.name, other.transport.name)
            var frame = Reader(sealed)
            XCTAssertThrowsError(try other.keys(challenge: challenge).reply.open(&frame, sequence: 1, header: Data(), limit: 1))
        }
    }

    // spec[verify digest.sealed+2] spec[verify session.live.revocation]
    func testTurnImageRequiresBothPeersToOptInAndRejectsRelabelledCodes() throws {
        let binding = random32()
        let now = Date(timeIntervalSince1970: 333)
        let ordinary = try HistoryInvitation(binding: binding, now: now)
        let image = try HistoryInvitation(binding: binding, now: now, mode: .turnPNG)
        XCTAssertTrue(ordinary.code.hasPrefix("vapor-history-v1:"))
        XCTAssertTrue(image.code.hasPrefix("vapor-history-v2:"))
        XCTAssertThrowsError(try HistoryInvitation(binding: binding, now: now, code: image.code))
        XCTAssertThrowsError(try HistoryInvitation(binding: binding, now: now, code: ordinary.code, mode: .turnPNG))
        let phone = try HistoryInvitation(binding: binding, now: now, code: image.code, mode: .turnPNG)
        XCTAssertEqual(try phone.remaining(.viewer, now: now.addingTimeInterval(-5)), .seconds(120))
        XCTAssertThrowsError(try image.remaining(.host, now: now.addingTimeInterval(-1)))
        XCTAssertEqual(try phone.remaining(.viewer, now: now.addingTimeInterval(115)), .seconds(5))
        XCTAssertThrowsError(try phone.remaining(.viewer, now: now.addingTimeInterval(120)))
        let altered = image.code.replacingOccurrences(of: "vapor-history-v2:", with: "vapor-history-v1:")
        let downgraded = try HistoryInvitation(binding: binding, now: now, code: altered)
        XCTAssertNotEqual(image.transport.name, downgraded.transport.name)
        XCTAssertEqual(image.transport.name, phone.transport.name)
        let challenge = random32()
        let sealed = try image.keys(challenge: challenge).reply.seal(Data([42]), sequence: 1, header: Data())
        var frame = Reader(sealed)
        XCTAssertThrowsError(try downgraded.keys(challenge: challenge).reply.open(&frame, sequence: 1, header: Data(), limit: 1))
        XCTAssertThrowsError(try HistoryInvitation(binding: binding, now: now.addingTimeInterval(120),
                                                   code: image.code, mode: .turnPNG))
    }

    func testScopeCodeExpiryAndIndependentKeys() throws {
        let binding = random32()
        let now = Date(timeIntervalSince1970: 333)
        let offered = try HistoryInvitation(binding: binding, now: now)
        let scanned = try HistoryInvitation(binding: binding, now: now, code: offered.code)
        let unrelated = try HistoryInvitation(binding: random32(), now: now, code: offered.code)
        XCTAssertEqual(offered.transport.name, scanned.transport.name)
        XCTAssertNotEqual(offered.transport.name, unrelated.transport.name)
        XCTAssertNotEqual(offered.transport.name, try HistoryInvitation(binding: binding, now: now).transport.name)
        XCTAssertThrowsError(try HistoryInvitation(binding: binding, now: now, code: offered.code + " "))
        XCTAssertThrowsError(try HistoryInvitation(binding: binding, now: now.addingTimeInterval(121), code: offered.code))
        XCTAssertThrowsError(try HistoryInvitation(binding: binding, now: now.addingTimeInterval(-10), code: offered.code))
        let nonce = random32()
        let reply = try offered.keys(challenge: nonce).reply.seal(Data([42]), sequence: 1, header: Data())
        func read(_ key: RecordKey, _ sequence: UInt64 = 1) throws -> Data {
            var reader = Reader(reply)
            return try key.open(&reader, sequence: sequence, header: Data(), limit: 1)
        }
        XCTAssertEqual(try read(scanned.keys(challenge: nonce).reply), Data([42]))
        XCTAssertThrowsError(try read(scanned.keys(challenge: nonce).request))
        XCTAssertThrowsError(try read(scanned.keys(challenge: nonce).reply, 2))
        XCTAssertThrowsError(try read(scanned.keys(challenge: random32()).reply))
        XCTAssertThrowsError(try read(unrelated.keys(challenge: nonce).reply))
    }

    // spec[verify field.agent.tabs+2] spec[verify session.live.revocation]
    func testTabLayoutCodesExpireAndCannotBecomeAnOriginalOrASummary() throws {
        let binding = random32()
        let now = Date(timeIntervalSince1970: 333)
        let grant = try HistoryInvitation(binding: binding, now: now, mode: .tabLayout)
        XCTAssertTrue(grant.code.hasPrefix("vapor-history-v4:"))
        XCTAssertEqual(grant.mode.domain, "history-v4-app-design")
        XCTAssertThrowsError(try HistoryInvitation(binding: binding, now: now.addingTimeInterval(120),
                                                        code: grant.code, mode: .tabLayout))
        let peer = try HistoryInvitation(binding: binding, now: now, code: grant.code, mode: .tabLayout)
        XCTAssertEqual(try peer.remaining(.viewer, now: now.addingTimeInterval(119)), .seconds(1))
        let challenge = random32()
        let sealed = try grant.keys(challenge: challenge).reply.seal(Data([42]), sequence: 1, header: Data())
        for mode in [HistoryInvitation.Mode.summaries, .turnPNG, .turnReply] {
            XCTAssertThrowsError(try HistoryInvitation(binding: binding, now: now, code: grant.code, mode: mode))
            let altered = grant.code.replacingOccurrences(of: grant.mode.prefix, with: mode.prefix)
            let other = try HistoryInvitation(binding: binding, now: now, code: altered, mode: mode)
            XCTAssertNotEqual(grant.transport.name, other.transport.name)
            var frame = Reader(sealed)
            XCTAssertThrowsError(try other.keys(challenge: challenge).reply.open(&frame, sequence: 1, header: Data(), limit: 1))
        }
    }

    // spec[verify field.agent.tabs+2] spec[verify session.live.revocation]
    @MainActor func testTabLayoutReadsOnlyOnePageAndWithdrawalPreventsFinalConfirmation() async throws {
        let binding = random32()
        for end in ["withdraw", "expand", "wrong owner"] {
            var reads = 0
            let host = try NearbyHistoryHost(binding: binding, loopback: true, mode: .tabLayout) { index in
                XCTAssertNil(index)
                reads += 1
                return Data([42])
            }
            defer { host.close() }
            let viewer = try await connect(end == "wrong owner" ? random32() : binding, to: host, mode: .tabLayout)
            defer { viewer.close() }
            if end != "wrong owner" {
                let approved = try await viewer.update(expand: nil)
                XCTAssertEqual(approved, Data([42]))
                XCTAssertNil(host.code)
                if end == "withdraw" { host.close() }
            }
            do {
                _ = try await viewer.update(expand: end == "expand" ? 1 : nil)
                XCTFail("An unauthorized tab request succeeded")
            } catch {}
            XCTAssertEqual(reads, end == "wrong owner" ? 0 : 1)
        }
    }

    @MainActor private func connect(_ binding: Data, to host: NearbyHistoryHost,
                                    mode: HistoryInvitation.Mode = .summaries) async throws -> NearbyHistoryViewer {
        let deadline = ContinuousClock.now + .seconds(4)
        while host.port == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        return try NearbyHistoryViewer(binding: binding, code: XCTUnwrap(host.code), loopback: XCTUnwrap(host.port), mode: mode)
    }

    // spec[verify digest.sealed+2] spec[verify session.live.revocation]
    @MainActor func testOneUseHistoryReadsThenRevocationWhileIdle() async throws {
        let binding = random32()
        let host = try NearbyHistoryHost(binding: binding, loopback: true) { chapter in
            Data([UInt8(chapter ?? 0)])
        }
        defer { host.close() }
        let viewer = try await connect(binding, to: host)
        defer { viewer.close() }
        var closed = false
        viewer.onClose = { closed = true }
        let overview = try await viewer.update(expand: nil)
        XCTAssertEqual(overview, Data([0]))
        XCTAssertNil(host.code)
        let expanded = try await viewer.update(expand: 2)
        XCTAssertEqual(expanded, Data([2]))
        host.close()
        let deadline = ContinuousClock.now + .seconds(3)
        while !closed && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(closed)
        do {
            _ = try await viewer.update(expand: nil)
            XCTFail("A revoked grant returned a page")
        } catch {}
    }

    @MainActor func testArticleFramesAboveTheChapterRangeUseTheSameAuthenticatedConnection() async throws {
        let binding = random32()
        let frame = Data(repeating: 42, count: 300 * 1024)
        let host = try NearbyHistoryHost(binding: binding, loopback: true) { request in
            switch request {
            case nil: return Data([1])
            case 1 << 31: return frame
            default: return Data()
            }
        }
        defer { host.close() }
        let viewer = try await connect(binding, to: host)
        defer { viewer.close() }
        let initial = try await viewer.update(expand: nil)
        XCTAssertEqual(initial, Data([1]))
        let article = try await viewer.update(expand: 1 << 31)
        XCTAssertEqual(article, frame)
        let stale = try await viewer.update(expand: Int(UInt32.max))
        XCTAssertTrue(stale.isEmpty)
    }

    @MainActor func testWrongAccountCannotCauseARead() async throws {
        let host = try NearbyHistoryHost(binding: random32(), loopback: true) { _ in
            XCTFail("An unverified client reached the local reader")
            return Data([1])
        }
        defer { host.close() }
        let viewer = try await connect(random32(), to: host)
        defer { viewer.close() }
        do {
            _ = try await viewer.update(expand: nil)
            XCTFail("An unrelated session could read")
        } catch {}
    }

    @MainActor func testRevocationBetweenReadAndReplyDiscardsTheLatePage() async throws {
        let binding = random32()
        var opened = false
        var stop: (() -> Void)?
        let host = try NearbyHistoryHost(binding: binding, loopback: true) { _ in
            opened = true
            stop?()
            return Data([99])
        }
        defer { host.close() }
        stop = { [weak host] in host?.close() }
        let viewer = try await connect(binding, to: host)
        defer { viewer.close() }
        do {
            _ = try await viewer.update(expand: nil)
            XCTFail("A late page escaped")
        } catch {}
        XCTAssertTrue(opened)
    }
}
#endif
