// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if canImport(CryptoKit)
import CryptoKit
import Foundation

/// Each operation addresses one generic-password account in the device audio service.
protocol DeviceAudioKeyItems: Sendable {
    func read(_ account: String) throws(AudioKeyStoreError) -> Data
    /// Returns false only if an item already occupies this account.
    func add(_ data: Data, account: String) throws(AudioKeyStoreError) -> Bool
    func remove(_ account: String) throws(AudioKeyStoreError)
}

/// Device audio key custody. The Mac app only plays recordings. The speech service, or
/// the app on a phone, owns creation. The backing items supply the device protection.
struct DeviceAudioKeyStore: AudioKeyStore {
    enum Access { case reader, writer }

    let items: any DeviceAudioKeyItems
    let access: Access

    private func index() throws(AudioKeyStoreError) -> DeviceAudioKeyIndex {
        try DeviceAudioKeyIndex(bytes: Array(items.read("index")))
    }

    private func deviceKey(_ id: AudioKeyId) throws(AudioKeyStoreError) -> SymmetricKey {
        var bytes = try items.read(id.hex)
        defer { bytes.resetBytes(in: bytes.startIndex..<bytes.endIndex) }
        guard bytes.count == 32 else { throw .denied }
        return SymmetricKey(data: bytes)
    }

    func wrappingKey(create: Bool) throws(AudioKeyStoreError) -> AudioKeyId {
        let roles: DeviceAudioKeyIndex
        do { roles = try index() }
        catch .missing where create && access == .writer {
            var generator = SystemRandomNumberGenerator()
            let id = AudioKeyId.random(using: &generator)
            var bytes = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            defer { bytes.resetBytes(in: bytes.startIndex..<bytes.endIndex) }
            guard try items.add(bytes, account: id.hex) else { throw .denied }
            if try items.add(Data(DeviceAudioKeyIndex(current: id).bytes), account: "index") { return id }
            // The other writer won the first index. Only this successful key add is ours.
            try items.remove(id.hex)
            roles = try index()
        }
        _ = try deviceKey(roles.wrappingID)
        return roles.wrappingID
    }

    func wrap(_ recordingKey: SymmetricKey, dek: AudioKeyId, under kek: AudioKeyId,
              recording: String) throws(AudioKeyStoreError) -> [UInt8] {
        guard access == .writer else { throw .denied }
        let roles = try index()
        guard kek == roles.current || kek == roles.pending else { throw .missing }
        let key = try deviceKey(kek)
        do { return try AudioKeyFile.wrap(recordingKey, dek: dek, kek: kek, under: key, recording: recording) }
        catch { throw .denied }
    }

    func unwrap(_ keyFile: [UInt8], recording: String) throws -> (key: SymmetricKey, dek: AudioKeyId, kek: AudioKeyId) {
        guard let layout = AudioKeyFileLayout.parse(keyFile) else { throw AudioSealFailure.keyFile }
        let key = try deviceKey(layout.kek)
        return (try AudioKeyFile.unwrap(keyFile, recording: recording, deviceKey: key), layout.dek, layout.kek)
    }
}
#endif
