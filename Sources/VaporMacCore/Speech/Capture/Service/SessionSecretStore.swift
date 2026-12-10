// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

// Where the process holding a recording keeps its session secret, behind a protocol so a later
// keychain store can take the place of memory. The XPC service keeps it in memory: it dies with
// the app, so nothing outlives it to read the item back.
//
// The item's bytes have fixed lengths, format byte first:
//
//     format (1, the value 1) | secret (32) | recording id length (1) | recording id (44, zero padded)
//     | instance id (16, all zero for the XPC service) | build length (1) | build (32, zero padded)
//
// 127 bytes in all. The secret is never printed: the item's description and reflection show a
// placeholder.

/// What a session secret store holds.
public struct SessionItem: Sendable, Equatable, CustomStringConvertible, CustomReflectable {
    public static let format: UInt8 = 1
    public static let maxRecordingBytes = 44
    public static let instanceBytes = 16
    public static let maxBuildBytes = 32
    /// The length of `bytes`.
    public static let byteCount = 1 + SpeechSessionSecret.byteCount + 1 + maxRecordingBytes + instanceBytes + 1 + maxBuildBytes

    public private(set) var secret: SpeechSessionSecret
    /// The recording the session holds; empty before any.
    public var recording: String
    /// The holding process's instance id; all zero for the XPC service.
    public var instance: [UInt8]
    public var build: String

    /// Nil when a field does not fit its fixed length.
    public init?(secret: SpeechSessionSecret, recording: String, instance: [UInt8] = [UInt8](repeating: 0, count: SessionItem.instanceBytes),
                 build: String) {
        guard recording.isEmpty || RecordingFolder.isRecordingId(recording), recording.utf8.count <= Self.maxRecordingBytes,
              instance.count == Self.instanceBytes, SpeechWire.isBuild(build)
        else { return nil }
        self.secret = secret
        self.recording = recording
        self.instance = instance
        self.build = build
    }

    /// The item's fixed-length bytes.
    public var bytes: [UInt8] {
        var out: [UInt8] = [Self.format]
        out += secret.bytes
        out.append(UInt8(recording.utf8.count))
        out += Array(recording.utf8) + [UInt8](repeating: 0, count: Self.maxRecordingBytes - recording.utf8.count)
        out += instance
        out.append(UInt8(build.utf8.count))
        out += Array(build.utf8) + [UInt8](repeating: 0, count: Self.maxBuildBytes - build.utf8.count)
        return out
    }

    /// The item `bytes` hold, or nil when they are not one.
    public init?(bytes: [UInt8]) {
        guard bytes.count == Self.byteCount, bytes[0] == Self.format else { return nil }
        var at = 1
        func take(_ count: Int) -> [UInt8] {
            defer { at += count }
            return Array(bytes[at..<(at + count)])
        }
        guard let secret = SpeechSessionSecret(bytes: take(SpeechSessionSecret.byteCount)) else { return nil }
        let recordingCount = Int(take(1)[0])
        let recordingField = take(Self.maxRecordingBytes)
        let instance = take(Self.instanceBytes)
        let buildCount = Int(take(1)[0])
        let buildField = take(Self.maxBuildBytes)
        guard recordingCount <= Self.maxRecordingBytes, buildCount <= Self.maxBuildBytes,
              recordingField[recordingCount...].allSatisfy({ $0 == 0 }), buildField[buildCount...].allSatisfy({ $0 == 0 })
        else { return nil }
        self.init(secret: secret, recording: String(decoding: recordingField[..<recordingCount], as: UTF8.self), instance: instance,
                  build: String(decoding: buildField[..<buildCount], as: UTF8.self))
    }

    public static func == (a: SessionItem, b: SessionItem) -> Bool {
        a.secret.matches(b.secret) && a.recording == b.recording && a.instance == b.instance && a.build == b.build
    }

    public var description: String { "SessionItem(secret: <redacted>, recording: \(recording.isEmpty ? "none" : recording), build: \(build))" }
    public var customMirror: Mirror { Mirror(self, children: [Mirror.Child]()) }
}

/// Where the session item is kept.
public protocol SessionSecretStore: AnyObject {
    func write(_ item: SessionItem) throws
    func read() throws -> SessionItem?
    func delete() throws
}

/// The XPC service's store: memory only, gone with the process.
public final class InMemorySessionSecretStore: SessionSecretStore {
    private var item: SessionItem?

    public init() {}

    public func write(_ item: SessionItem) throws { self.item = item }
    public func read() throws -> SessionItem? { item }
    public func delete() throws { item = nil }
}
