// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if canImport(CryptoKit)
import CryptoKit
import Foundation
@testable import VaporSpeechCore

/// The key store's double: device audio keys and the index item in memory, with the real
/// store's layout and rules, and each operation told to answer each error. It exists only in
/// this test target; no product target can make one, and a source check proves it.
///
/// Items are kept as the keychain would keep them: generic passwords by account, the index
/// under `index` (byte 0 the format `1`, bytes 1 to 8 the current `kek_id`, 9 to 16 the
/// pending one or zeros, byte 17 the number n of retiring keys, then n ids; exactly 18 + 8n
/// bytes, n at most 8), and each key under its id in hex.
final class InMemoryAudioKeyStore: AudioKeyStore, DeviceAudioKeyItems, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: [UInt8]] = [:]
    /// Errors to answer, by operation, until cleared.
    var failWrappingKey: AudioKeyStoreError?
    var failWrap: AudioKeyStoreError?
    var failUnwrap: AudioKeyStoreError?
    /// Called between adding a first key and adding the index naming it: another creator
    /// may run here.
    var betweenFirstAdds: (() -> Void)?
    private(set) var keysMade = 0
    private(set) var calls = 0

    init() {}

    // MARK: The items

    static let indexAccount = "index"

    func item(_ account: String) -> [UInt8]? { lock.withLock { items[account] } }
    func setItem(_ account: String, _ data: [UInt8]?) { lock.withLock { items[account] = data } }
    var accounts: [String] { lock.withLock { items.keys.sorted() } }

    var failRead: AudioKeyStoreError?
    var indexAddFailure: (error: AudioKeyStoreError, afterWrite: Bool)?

    func read(_ account: String) throws(AudioKeyStoreError) -> Data {
        if let failRead { throw failRead }
        guard let value = item(account) else { throw .missing }
        return Data(value)
    }

    func add(_ data: Data, account: String) throws(AudioKeyStoreError) -> Bool {
        if account == Self.indexAccount, let f = indexAddFailure, !f.afterWrite { throw f.error }
        let inserted = lock.withLock {
            guard items[account] == nil else { return false }
            items[account] = Array(data)
            if account != Self.indexAccount { keysMade += 1 }
            return true
        }
        if inserted, account != Self.indexAccount { betweenFirstAdds?() }
        if inserted, account == Self.indexAccount, let f = indexAddFailure { throw f.error }
        return inserted
    }

    func remove(_ account: String) { setItem(account, nil) }

    func index() throws(AudioKeyStoreError) -> DeviceAudioKeyIndex {
        try DeviceAudioKeyIndex(bytes: Array(read(Self.indexAccount)))
    }

    var writer: DeviceAudioKeyStore { DeviceAudioKeyStore(items: self, access: .writer) }

    /// Puts a device key with known bytes as the current one, for the vectors.
    func install(_ key: [UInt8], id: AudioKeyId) {
        setItem(id.hex, key)
        setItem(Self.indexAccount, DeviceAudioKeyIndex(current: id).bytes)
    }

    // MARK: AudioKeyStore

    func wrappingKey(create: Bool) throws(AudioKeyStoreError) -> AudioKeyId {
        lock.withLock { calls += 1 }
        if let failWrappingKey { throw failWrappingKey }
        return try writer.wrappingKey(create: create)
    }

    func wrap(_ recordingKey: SymmetricKey, dek: AudioKeyId, under kek: AudioKeyId, recording: String) throws(AudioKeyStoreError) -> [UInt8] {
        lock.withLock { calls += 1 }
        if let failWrap { throw failWrap }
        return try writer.wrap(recordingKey, dek: dek, under: kek, recording: recording)
    }

    func unwrap(_ keyFile: [UInt8], recording: String) throws -> (key: SymmetricKey, dek: AudioKeyId, kek: AudioKeyId) {
        lock.withLock { calls += 1 }
        if let failUnwrap { throw failUnwrap }
        return try writer.unwrap(keyFile, recording: recording)
    }

    /// The recording key in `keyFile`, for checks.
    func recordingKey(_ keyFile: [UInt8], recording: String) -> SymmetricKey? {
        try? unwrap(keyFile, recording: recording).key
    }
}
#endif
