// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

/// The value of the device audio keychain's single index item. It contains key identifiers only.
/// Each change produces a complete proposed replacement for one atomic item update.
struct DeviceAudioKeyIndex: Equatable, Sendable {
    private(set) var current: AudioKeyId
    private(set) var pending: AudioKeyId?
    private(set) var retiring: [AudioKeyId]
    private static let emptyID = [UInt8](repeating: 0, count: 8)
    private static let limit = 8

    enum TransitionError: Error, Equatable {
        case retiringFull, invalidNewID, wrongPending
    }

    init(current: AudioKeyId) {
        self.current = current
        pending = nil
        retiring = []
    }

    init(bytes: [UInt8]) throws(AudioKeyStoreError) {
        guard (18...82).contains(bytes.count), bytes[0] == 1 else { throw .denied }
        let count = Int(bytes[17])
        guard count <= Self.limit, bytes.count == 18 + 8 * count else { throw .denied }
        func id(at offset: Int) -> AudioKeyId { AudioKeyId(Array(bytes[offset..<(offset + 8)]))! }
        current = id(at: 1)
        let next = id(at: 9)
        pending = next.bytes == Self.emptyID ? nil : next
        retiring = (0..<count).map { id(at: 18 + 8 * $0) }
        let all = [current] + (pending.map { [$0] } ?? []) + retiring
        guard Set(all).count == all.count else { throw .denied }
    }

    var bytes: [UInt8] {
        [1] + current.bytes + (pending?.bytes ?? Self.emptyID) + [UInt8(retiring.count)] + retiring.flatMap(\.bytes)
    }

    var wrappingID: AudioKeyId { pending ?? current }

    /// A repeated begin resumes the pending rotation without allocating a second key item.
    func beginningRotation(makeID: () throws -> AudioKeyId) throws -> Self {
        if pending != nil { return self }
        guard retiring.count < Self.limit else { throw TransitionError.retiringFull }
        let id = try makeID()
        guard id.bytes != Self.emptyID, id != current, !retiring.contains(id) else { throw TransitionError.invalidNewID }
        var next = self
        next.pending = id
        return next
    }

    /// Commit the role switch only after the caller's qualifying pass for this exact pending key.
    func finishingRotation(under id: AudioKeyId) throws(TransitionError) -> Self {
        guard pending == id else { throw .wrongPending }
        guard retiring.count < Self.limit else { throw .retiringFull }
        var next = self
        next.retiring.append(current)
        next.current = id
        next.pending = nil
        return next
    }

    /// Forget only retiring IDs that a complete file scan proved unreferenced.
    /// Removal of the actual key items follows successful persistence of these role changes.
    func removingRetiring(_ unreferenced: Set<AudioKeyId>) -> Self {
        var next = self
        next.retiring.removeAll(where: unreferenced.contains)
        return next
    }
}
