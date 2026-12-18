// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if compiler(>=6.2) && canImport(Network) && canImport(CryptoKit)
import Foundation
import XCTest
@testable import VaporTabLink

final class NearbyScheduleTests: XCTestCase {
    // spec[verify mission.edit.proposal]
    func testScheduleScanCannotUpgradeAReadCodeOrOutliveItsReview() throws {
        let binding = random32()
        let now = Date(timeIntervalSince1970: 1234)
        let host = try ScheduleInvitation(binding: binding, now: now)
        let phone = try ScheduleInvitation(binding: binding, code: host.code, now: now)
        let history = try HistoryInvitation(binding: binding, now: now)
        XCTAssertThrowsError(try ScheduleInvitation(binding: binding, code: history.code, now: now))
        XCTAssertThrowsError(try HistoryInvitation(binding: binding, now: now, code: host.code))
        let relabelled = history.code.replacingOccurrences(of: history.mode.prefix, with: ScheduleInvitation.prefix)
        let fake = try ScheduleInvitation(binding: binding, code: relabelled, now: now)
        let session = try ScheduleInvitation(binding: binding, purpose: .sessionMission, now: now)
        XCTAssertThrowsError(try ScheduleInvitation(binding: binding, code: session.code, now: now))
        XCTAssertThrowsError(try ScheduleInvitation(binding: binding, code: host.code, purpose: .sessionMission, now: now))
        let renamed = host.code.replacingOccurrences(of: ScheduleInvitation.prefix, with: ReviewPurpose.sessionMission.prefix)
        let changed = try ScheduleInvitation(binding: binding, code: renamed, purpose: .sessionMission, now: now)
        XCTAssertNotEqual(changed.transport.name, host.transport.name)
        XCTAssertEqual(try ScheduleInvitation(binding: binding, code: session.code, purpose: .sessionMission, now: now)
            .transport.name, session.transport.name)
        let other = try ScheduleInvitation(binding: random32(), code: host.code, now: now)
        XCTAssertNotEqual(fake.transport.name, history.transport.name)
        XCTAssertNotEqual(other.transport.name, host.transport.name)
        XCTAssertEqual(phone.transport.name, host.transport.name)
        XCTAssertThrowsError(try ScheduleInvitation(binding: binding, code: host.code, now: now.addingTimeInterval(120)))
        XCTAssertThrowsError(try phone.remaining(paired: false, now: now.addingTimeInterval(120)))
        XCTAssertEqual(try host.remaining(paired: true, now: now.addingTimeInterval(299)), .seconds(1))
        XCTAssertThrowsError(try phone.remaining(paired: true, now: now.addingTimeInterval(300)))
        let nonce = random32()
        let match = host.keys(nonce).match(Data([1]))
        XCTAssertEqual(phone.keys(nonce).match(Data([1])), match)
        XCTAssertNotEqual(phone.keys(nonce).match(Data([2])), match)
        XCTAssertNotEqual(other.keys(nonce).match(Data([1])), match)
        let reply = try host.keys(nonce).reply.seal(Data([65]), sequence: 1, header: Data(), requestHash: digest(Data([4])))
        var frame = Reader(reply)
        XCTAssertThrowsError(try phone.keys(nonce).reply.open(&frame, sequence: 1, header: Data(),
                                                             requestHash: digest(Data([5])), limit: 10))
        frame = Reader(reply)
        XCTAssertThrowsError(try phone.keys(nonce).reply.open(&frame, sequence: 2, header: Data(),
                                                             requestHash: digest(Data([4])), limit: 10))
    }

    @MainActor private func connect(_ binding: Data, _ host: NearbyScheduleHost) async throws -> NearbyScheduleViewer {
        let deadline = ContinuousClock.now + .seconds(4)
        while host.port == nil && .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        return try NearbyScheduleViewer(binding: binding, code: XCTUnwrap(host.code), loopback: XCTUnwrap(host.port))
    }

    // spec[verify mission.edit.chat] spec[verify mission.edit.proposal]
    @MainActor func testOnePreviewThenOneExactConfirmationInThisVisit() async throws {
        let binding = random32()
        var received = [ScheduleStep]()
        var match = ""
        let host = try NearbyScheduleHost(binding: binding, loopback: true) { step, data, code in
            received.append(step)
            XCTAssertEqual(data, Data([UInt8(step.rawValue)]))
            XCTAssertEqual(code, match)
            return Data([UInt8(step.rawValue) + 10])
        }
        defer { host.close() }
        let phone = try await connect(binding, host)
        defer { phone.close() }
        do { _ = try await phone.confirm(Data([2])); XCTFail("Applied without a preview") } catch {}
        XCTAssertTrue(received.isEmpty)
        let proposal = try await phone.preview(Data([1])) { match = $0 }
        XCTAssertNil(host.code)
        XCTAssertEqual(match.count, 8)
        XCTAssertEqual(proposal, Data([11]))
        do { _ = try await phone.preview(Data([1])) { _ in }; XCTFail("Reused the preview") } catch {}
        XCTAssertEqual(received, [.preview])
        let saved = try await phone.confirm(Data([2]))
        XCTAssertEqual(saved, Data([12]))
        do { _ = try await phone.confirm(Data([2])); XCTFail("Reused the receipt") } catch {}
        XCTAssertEqual(received, [.preview, .confirm])
    }

    // spec[verify mission.edit.chat] spec[verify mission.edit.metered+2]
    @MainActor func testDisconnectWithdrawsBothPendingMacApprovals() async throws {
        for waiting in [ScheduleStep.preview, .confirm] {
            let binding = random32()
            var offered = false, stopped = false
            let host = try NearbyScheduleHost(binding: binding, loopback: true) { step, _, _ in
                if step == waiting {
                    offered = true
                    try await Task.sleep(for: .seconds(5))
                    XCTFail("Consent outlived the phone")
                }
                return Data([3])
            }
            defer { host.close() }
            host.onClose = { stopped = true }
            let phone = try await connect(binding, host)
            defer { phone.close() }
            let task = Task {
                _ = try await phone.preview(Data([1])) { _ in }
                if waiting == .confirm { _ = try await phone.confirm(Data([2])) }
            }
            let until = ContinuousClock.now + .seconds(4)
            while !offered && .now < until { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(offered)
            task.cancel()
            do { try await task.value; XCTFail("A cancelled request completed") } catch {}
            let deadline = ContinuousClock.now + .seconds(3)
            while !stopped && .now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(stopped)
            XCTAssertFalse(host.connected)
        }
    }

    @MainActor func testMacWithdrawalWhilePhoneReviewsInvalidatesConfirmation() async throws {
        let binding = random32()
        let host = try NearbyScheduleHost(binding: binding, loopback: true) { step, _, _ in
            XCTAssertEqual(step, .preview)
            return Data([3])
        }
        defer { host.close() }
        let phone = try await connect(binding, host)
        defer { phone.close() }
        _ = try await phone.preview(Data([1])) { _ in }
        host.close()
        let deadline = ContinuousClock.now + .seconds(3)
        while phone.current && .now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(phone.current)
        do { _ = try await phone.confirm(Data([2])); XCTFail("Confirmed after withdrawal") } catch {}
    }
}
#endif
