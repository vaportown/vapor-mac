// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if canImport(CryptoKit)
import CryptoKit
import XCTest
@testable import VaporSpeechCore

final class DeviceAudioKeyStoreTests: XCTestCase {
    private let recording = "rec_01TESTVECTOR"
    private let id = AudioKeyId([1, 2, 3, 4, 5, 6, 7, 8])!

    func testOnlyAbsentIndexAndItsWriterCanCreateTheFirstKey() throws {
        let items = InMemoryAudioKeyStore()
        let reader = DeviceAudioKeyStore(items: items, access: .reader)
        XCTAssertThrowsError(try reader.wrappingKey(create: true)) { XCTAssertEqual($0 as? AudioKeyStoreError, .missing) }
        for failure: AudioKeyStoreError in [.locked, .denied, .unavailable] {
            items.failRead = failure
            XCTAssertThrowsError(try items.writer.wrappingKey(create: true)) { XCTAssertEqual($0 as? AudioKeyStoreError, failure) }
        }
        items.failRead = nil
        XCTAssertTrue(items.accounts.isEmpty)
        let kek = try items.writer.wrappingKey(create: true)
        let key = SymmetricKey(size: .bits256)
        let wrapped = try items.writer.wrap(key, dek: id, under: kek, recording: recording)
        XCTAssertEqual(try reader.unwrap(wrapped, recording: recording).key, key)
        XCTAssertThrowsError(try reader.wrap(key, dek: id, under: kek, recording: recording)) {
            XCTAssertEqual($0 as? AudioKeyStoreError, .denied)
        }
        XCTAssertThrowsError(try reader.unwrap(wrapped, recording: "rec_OTHER")) { XCTAssertEqual($0 as? AudioSealFailure, .keyFile) }
        items.setItem(kek.hex, [1, 2, 3])
        XCTAssertThrowsError(try items.writer.wrappingKey(create: true)) { XCTAssertEqual($0 as? AudioKeyStoreError, .denied) }
        items.setItem(kek.hex, nil)
        XCTAssertThrowsError(try items.writer.wrappingKey(create: true)) { XCTAssertEqual($0 as? AudioKeyStoreError, .missing) }
        XCTAssertEqual(items.keysMade, 1)
    }

    func testInterruptedIndexCreationRecoversOnlyFromTheDurableResult() throws {
        for afterWrite in [false, true] {
            let items = InMemoryAudioKeyStore()
            items.indexAddFailure = (.unavailable, afterWrite)
            XCTAssertThrowsError(try items.writer.wrappingKey(create: true)) { XCTAssertEqual($0 as? AudioKeyStoreError, .unavailable) }
            let before = items.accounts
            items.indexAddFailure = nil
            let key = try items.writer.wrappingKey(create: true)
            XCTAssertEqual(try items.index().current, key)
            XCTAssertEqual(items.keysMade, afterWrite ? 1 : 2)
            XCTAssertEqual(before.contains(key.hex), afterWrite)
            XCTAssertTrue(Set(before).isSubset(of: Set(items.accounts)))
        }
    }

    func testRetiringKeysOpenExistingRecordingsWithoutAllowingNewWraps() throws {
        let items = InMemoryAudioKeyStore()
        items.install(Array(repeating: 7, count: 32), id: id)
        let key = SymmetricKey(size: .bits256)
        let wrapped = try items.writer.wrap(key, dek: id, under: id, recording: recording)
        let next = AudioKeyId([2, 3, 4, 5, 6, 7, 8, 9])!
        items.setItem(next.hex, Array(repeating: 9, count: 32))
        let pending = try items.index().beginningRotation { next }
        items.setItem(InMemoryAudioKeyStore.indexAccount, pending.bytes)
        XCTAssertEqual(try items.writer.wrappingKey(create: false), next)
        items.setItem(InMemoryAudioKeyStore.indexAccount, try pending.finishingRotation(under: next).bytes)
        XCTAssertThrowsError(try items.writer.wrap(key, dek: id, under: id, recording: recording)) {
            XCTAssertEqual($0 as? AudioKeyStoreError, .missing)
        }
        XCTAssertEqual(try items.writer.unwrap(wrapped, recording: recording).key, key)
    }
}
#endif
