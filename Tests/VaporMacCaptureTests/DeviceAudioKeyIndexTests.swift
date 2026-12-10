// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporSpeechCore

final class DeviceAudioKeyIndexTests: XCTestCase {
    private func id(_ byte: UInt8) -> AudioKeyId {
        AudioKeyId([UInt8](repeating: byte, count: 8))!
    }

    func testGoldenRoleEncodingAndEveryPartialItemIsRefused() throws {
        let first = DeviceAudioKeyIndex(current: id(1))
        let pending = try first.beginningRotation { id(2) }
        let second = try pending.finishingRotation(under: id(2))
        let index = try second.beginningRotation { id(3) }
        let golden = [UInt8(1)] + id(2).bytes + id(3).bytes + [1] + id(1).bytes
        XCTAssertEqual(index.bytes, golden)
        XCTAssertEqual(try DeviceAudioKeyIndex(bytes: golden), index)
        for size in 0..<golden.count {
            XCTAssertThrowsError(try DeviceAudioKeyIndex(bytes: Array(golden.prefix(size)))) { error in
                XCTAssertEqual(error as? AudioKeyStoreError, .denied)
            }
        }
        func record(pending: UInt8, retiring: [UInt8]) -> [UInt8] {
            var bytes: [UInt8] = [1]
            bytes += id(1).bytes
            bytes += id(pending).bytes
            bytes.append(UInt8(retiring.count))
            for byte in retiring { bytes += id(byte).bytes }
            return bytes
        }
        var newerFormat = golden
        newerFormat[0] = 2
        let damagedRecords: [[UInt8]] = [
            newerFormat, golden + [0], record(pending: 1, retiring: []),
            record(pending: 2, retiring: [2]), record(pending: 0, retiring: [2, 2]),
            record(pending: 0, retiring: Array(repeating: 3, count: 9)),
        ]
        for damaged in damagedRecords {
            XCTAssertThrowsError(try DeviceAudioKeyIndex(bytes: damaged)) { error in
                XCTAssertEqual(error as? AudioKeyStoreError, .denied)
            }
        }
    }

    func testAStartAfterReopeningEachDurableRoleChangeSelectsTheRightKey() throws {
        let initial = DeviceAudioKeyIndex(current: id(1))
        var created = 0
        func next() -> AudioKeyId {
            created += 1
            return id(2)
        }
        let pending = try initial.beginningRotation(makeID: next)
        XCTAssertEqual(created, 1)
        let restarted = try DeviceAudioKeyIndex(bytes: pending.bytes)
        XCTAssertEqual(restarted.wrappingID, id(2))
        XCTAssertEqual(try restarted.beginningRotation(makeID: next), restarted)
        XCTAssertEqual(created, 1)
        XCTAssertThrowsError(try restarted.finishingRotation(under: id(3)))
        let finished = try restarted.finishingRotation(under: id(2))
        let reopened = try DeviceAudioKeyIndex(bytes: finished.bytes)
        XCTAssertEqual(reopened.current, id(2))
        XCTAssertEqual(reopened.wrappingID, id(2))
        XCTAssertNil(reopened.pending)
        XCTAssertEqual(reopened.retiring, [id(1)])
        XCTAssertThrowsError(try reopened.beginningRotation { id(1) })
        XCTAssertThrowsError(try reopened.beginningRotation { id(2) })
        XCTAssertThrowsError(try reopened.beginningRotation { id(0) })
        let remaining = reopened.removingRetiring([id(1), id(2), id(7)])
        XCTAssertEqual(remaining, DeviceAudioKeyIndex(current: id(2)))
        XCTAssertEqual(try DeviceAudioKeyIndex(bytes: remaining.bytes), remaining)
        XCTAssertEqual(initial.wrappingID, id(1))
    }

    func testAFullRetiringListRefusesBeforeAllocatingAndContinuesAfterCleanup() throws {
        var current = DeviceAudioKeyIndex(current: id(0))
        for i: UInt8 in 1...8 {
            current = try current.beginningRotation { id(i) }.finishingRotation(under: id(i))
        }
        XCTAssertEqual(current.bytes.count, 82)
        XCTAssertEqual(try DeviceAudioKeyIndex(bytes: current.bytes), current)
        XCTAssertThrowsError(try current.beginningRotation {
            XCTFail("A full index must not allocate an item")
            return id(9)
        }) {
            XCTAssertEqual($0 as? DeviceAudioKeyIndex.TransitionError, .retiringFull)
        }
        let partial = current.removingRetiring([id(1)])
        XCTAssertTrue(partial.retiring.contains(id(0)))
        XCTAssertEqual(try partial.beginningRotation { id(9) }.wrappingID, id(9))
    }
}
