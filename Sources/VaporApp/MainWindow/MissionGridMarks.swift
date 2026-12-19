// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CryptoKit
import Darwin
import Foundation
import VaporMacCore

/// A separate versioned file keeps released session-mark writers from dropping
/// Mission rows. Subjects and fractional keys are retained for a later import.
struct MissionGridMarks: Codable {
    struct Mark: Codable {
        var pinned: Bool
        var gridKey: String

        enum CodingKeys: String, CodingKey { case pinned; case gridKey = "grid_key" }
    }

    private let version: Int
    private(set) var marks: [String: Mark]

    init() { version = 1; marks = [:] }

    func pinned(_ subject: String) -> Bool { marks[subject]?.pinned == true }

    func arrange(_ rows: [VaporMission], observed: [MissionGridKey: Int] = [:]) -> [VaporMission] {
        guard rows.count > 1, !marks.isEmpty || !observed.isEmpty else { return rows }
        // Resolve each host and placement once. Refresh breaks ties by first sight.
        // A move has no observation ranks and keeps the current order for ties.
        var order = rows.indices.map { index in
            let key = rows[index].gridKey
            return (index: index, mark: marks[key.subject], rank: observed[key] ?? 0)
        }
        order.sort { left, right in
            let l = left.mark, r = right.mark
            if (l?.pinned == true) != (r?.pinned == true) { return l?.pinned == true }
            if l?.gridKey != r?.gridKey {
                guard let l else { return true }
                guard let r else { return false }
                return FractionalKey.precedes(l.gridKey, r.gridKey)
            }
            if left.rank != right.rank { return left.rank < right.rank }
            return left.index < right.index
        }
        return order.map { rows[$0.index] }
    }

    mutating func move(_ subject: String, onto target: String?, rows: [VaporMission]) -> Bool {
        let present = Set(rows.map { $0.gridKey.subject })
        guard present.contains(subject) else { return false }
        // Dropping across the pin boundary does not change the pin. The menu's
        // explicit Pin/Unpin operation (nil target) appends to the other group.
        let pin = target == nil ? !pinned(subject) : pinned(subject)
        let order = arrange(rows).map { $0.gridKey.subject }.filter { pinned($0) == pin }
        let index: Int
        if let target {
            guard target != subject, let position = order.firstIndex(of: target) else { return false }
            index = position
        } else { index = order.count }
        let keys = marks.mapValues(\.gridKey)
        for (id, key) in SessionGrid.keysForMove(subject: subject, to: index, order: order, keys: keys) {
            marks[id] = Mark(pinned: id == subject ? pin : pinned(id), gridKey: key)
        }
        return true
    }

    static func file(in root: URL, mode: RelayConnectionMode) -> URL {
        let digest: [UInt8]
        switch mode {
        case .local(let endpoint):
            digest = Array(SHA256.hash(data: Data(("local:" + endpoint.rawString).utf8)))
        case .cloudRelay(let origin, let token):
            digest = Array(HMAC<SHA256>.authenticationCode(for: Data(("town.vapor.mission-marks.v1/" + origin.absoluteString).utf8),
                                                          using: SymmetricKey(data: Data(token.utf8))))
        }
        let name = digest.map { String(format: "%02x", $0) }.joined() + ".json"
        return root.appendingPathComponent(name)
    }

    static func load(_ url: URL) throws -> Self {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { return Self() }
        var saved = try JSONDecoder().decode(Self.self, from: data)
        guard saved.version == 1, saved.marks.values.allSatisfy({ FractionalKey.isValid($0.gridKey) }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        for (subject, mark) in saved.marks where subject.hasPrefix("mission/") {
            let key = MissionGridKey.placement(subject)
            guard key != subject else { continue }
            if saved.marks[key] == nil { saved.marks[key] = mark }
            saved.marks.removeValue(forKey: subject)
        }
        return saved
    }

    static func update(_ url: URL, _ change: (inout Self) -> Bool) throws -> Self {
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lock = open(url.appendingPathExtension("lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw CocoaError(.fileLocking) }
        var latest = try load(url)
        if change(&latest) {
            try SessionMarksFile.writePrivately(JSONEncoder().encode(latest), to: url)
        }
        return latest
    }
}
