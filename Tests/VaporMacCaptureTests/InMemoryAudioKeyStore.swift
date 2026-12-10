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
final class InMemoryAudioKeyStore: AudioKeyStore, @unchecked Sendable {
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

    /// Adds an item; false when the account is taken (`errSecDuplicateItem`).
    private func add(_ account: String, _ data: [UInt8]) -> Bool {
        lock.withLock {
            guard items[account] == nil else { return false }
            items[account] = data
            return true
        }
    }

    /// A missing item can start a store. A malformed item is an explicit refusal.
    func index() throws(AudioKeyStoreError) -> DeviceAudioKeyIndex {
        guard let data = item(Self.indexAccount) else { throw .missing }
        return try DeviceAudioKeyIndex(bytes: data)
    }

    private func deviceKey(_ id: AudioKeyId) throws(AudioKeyStoreError) -> SymmetricKey {
        guard let bytes = item(id.hex), bytes.count == 32 else { throw .missing }
        return SymmetricKey(data: bytes)
    }

    /// Puts a device key with known bytes as the current one, for the vectors.
    func install(_ key: [UInt8], id: AudioKeyId) {
        setItem(id.hex, key)
        setItem(Self.indexAccount, DeviceAudioKeyIndex(current: id).bytes)
    }

    // MARK: AudioKeyStore

    func wrappingKey(create: Bool) throws(AudioKeyStoreError) -> AudioKeyId {
        lock.withLock { calls += 1 }
        if let failWrappingKey { throw failWrappingKey }
        let found: DeviceAudioKeyIndex
        do {
            found = try index()
        } catch .missing where create {
            // Only a store that answered "no index" makes a first key.
            var generator = SystemRandomNumberGenerator()
            let id = AudioKeyId.random(using: &generator)
            let key = SymmetricKey(size: .bits256).withUnsafeBytes { Array($0) }
            guard add(id.hex, key) else { throw .denied }
            lock.withLock { keysMade += 1 }
            betweenFirstAdds?()
            if add(Self.indexAccount, DeviceAudioKeyIndex(current: id).bytes) {
                return id
            }
            // Another creator won: delete the key just added and read its index.
            setItem(id.hex, nil)
            found = try index()
        }
        let wrapping = found.wrappingID
        guard item(wrapping.hex) != nil else { throw .missing }
        return wrapping
    }

    func wrap(_ recordingKey: SymmetricKey, dek: AudioKeyId, under kek: AudioKeyId, recording: String) throws(AudioKeyStoreError) -> [UInt8] {
        lock.withLock { calls += 1 }
        if let failWrap { throw failWrap }
        let roles = try index()
        guard kek == roles.current || kek == roles.pending else { throw .missing }
        let device = try deviceKey(kek)
        do {
            return try AudioKeyFile.wrap(recordingKey, dek: dek, kek: kek, under: device, recording: recording)
        } catch {
            throw .denied
        }
    }

    func unwrap(_ keyFile: [UInt8], recording: String) throws -> (key: SymmetricKey, dek: AudioKeyId, kek: AudioKeyId) {
        lock.withLock { calls += 1 }
        if let failUnwrap { throw failUnwrap }
        guard let layout = AudioKeyFileLayout.parse(keyFile) else { throw AudioSealFailure.keyFile }
        let device = try deviceKey(layout.kek)
        let key = try AudioKeyFile.unwrap(keyFile, recording: recording, deviceKey: device)
        return (key, layout.dek, layout.kek)
    }

    /// The recording key in `keyFile`, for checks.
    func recordingKey(_ keyFile: [UInt8], recording: String) -> SymmetricKey? {
        try? unwrap(keyFile, recording: recording).key
    }
}
#endif
