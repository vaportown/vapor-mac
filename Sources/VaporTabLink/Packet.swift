// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if compiler(>=6.2) && canImport(CryptoKit)
import CryptoKit
import Foundation

/// Every wire integer is big endian. Each variable-length field either has a
/// length prefix or consumes the remainder of a size-limited packet.
func bytes<T: FixedWidthInteger>(_ value: T) -> Data {
    withUnsafeBytes(of: value.bigEndian) { Data($0) }
}

func digest(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

func transcript(_ domain: String, _ fields: Data...) -> Data {
    var data = Data("vapor-tab-v1/\(domain)\0".utf8)
    for field in fields {
        data.append(bytes(UInt64(field.count)))
        data.append(field)
    }
    return data
}

func random32() -> Data {
    SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
}

func checkTime(_ now: Date, since start: Date, lifetime: TimeInterval) throws {
    guard (0..<lifetime).contains(now.timeIntervalSince(start)) else { throw TabLinkError.expired }
}

func milliseconds(_ now: Date) throws -> UInt64 {
    let time = now.timeIntervalSince1970 * 1000
    guard time >= 0, time < 1e15 else { throw TabLinkError.expired }
    return UInt64(time)
}

/// The host issues and enforces each expiry on its own clock. The phone may
/// lag it slightly at issuance, but it never accepts an elapsed deadline.
enum LinkClock {
    case host, viewer

    func check(expiry: UInt64, lifetimeMS: UInt64, now: Date) throws {
        let time = try milliseconds(now)
        let lag: UInt64 = self == .viewer ? 5_000 : 0
        guard time < expiry, expiry - time <= lifetimeMS + lag else { throw TabLinkError.expired }
    }
}

enum Packet: UInt8 {
    case pair = 1, paired, challenge, challenged, open, opened, request, reply

    var header: Data { Data([1, rawValue]) }
}

struct Reader {
    private var data: Data

    init(_ data: Data) {
        self.data = data
    }

    mutating func header(limit: Int) throws -> Packet {
        guard data.count <= limit, try number(UInt8.self) == 1,
              let packet = try Packet(rawValue: number(UInt8.self))
        else { throw TabLinkError.invalid }
        return packet
    }

    mutating func take(_ count: Int) throws -> Data {
        guard count >= 0, data.count >= count else { throw TabLinkError.invalid }
        defer { data = data.dropFirst(count) }
        return Data(data.prefix(count))
    }

    mutating func number<T: FixedWidthInteger & UnsignedInteger>(_ type: T.Type) throws -> T {
        try take(MemoryLayout<T>.size).reduce(0) { ($0 << 8) | T($1) }
    }

    mutating func rest(limit: Int) throws -> Data {
        guard data.count <= limit else { throw TabLinkError.invalid }
        return try take(data.count)
    }

    func finish() throws {
        guard data.isEmpty else { throw TabLinkError.invalid }
    }
}

struct Pins {
    let host: P256.Signing.PublicKey
    let viewer: P256.Signing.PublicKey
    let identity: Data

    init(hostID: String, host: Data, viewer: Data) throws {
        guard TabContext.validHost(hostID), host != viewer else { throw TabLinkError.invalid }
        self.host = try Self.key(host)
        self.viewer = try Self.key(viewer)
        identity = digest(transcript("pins", Data(hostID.utf8), digest(host), digest(viewer)))
    }

    static func key(_ data: Data) throws -> P256.Signing.PublicKey {
        guard data.count == 65, data.first == 4,
              let key = try? P256.Signing.PublicKey(x963Representation: data),
              key.x963Representation == data else { throw TabLinkError.invalid }
        return key
    }

    static func verify(_ signature: Data, for data: Data, by key: P256.Signing.PublicKey) throws {
        guard (8...72).contains(signature.count),
              let proof = try? P256.Signing.ECDSASignature(derRepresentation: signature),
              key.isValidSignature(proof, for: data) else { throw TabLinkError.unauthorized }
    }
}

/// A distinct key for every direction and phase permits an implicit nonce
/// counter. A failed send must end the exchange before reusing a counter.
struct RecordKey {
    private let key: SymmetricKey
    private let context: Data

    init(secret: SymmetricKey, salt: Data, purpose: String, binding: Data) {
        context = transcript(purpose, binding)
        key = HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, salt: salt, info: context, outputByteCount: 32)
    }

    private func nonce(_ sequence: UInt64) throws -> AES.GCM.Nonce {
        try AES.GCM.Nonce(data: bytes(UInt32(0)) + bytes(sequence))
    }

    func seal(_ data: Data, sequence: UInt64, header: Data, requestHash: Data = Data()) throws -> Data {
        let aad = transcript("record", context, header, bytes(sequence), requestHash)
        let box = try AES.GCM.seal(data, using: key, nonce: nonce(sequence), authenticating: aad)
        return header + bytes(sequence) + box.ciphertext + box.tag
    }

    func open(_ reader: inout Reader, sequence: UInt64, header: Data, requestHash: Data = Data(),
              limit: Int) throws -> Data {
        guard try reader.number(UInt64.self) == sequence else { throw TabLinkError.unauthorized }
        let body = try reader.rest(limit: limit + 16)
        guard body.count >= 16 else { throw TabLinkError.invalid }
        let box = try AES.GCM.SealedBox(nonce: nonce(sequence), ciphertext: body.dropLast(16), tag: body.suffix(16))
        let aad = transcript("record", context, header, bytes(sequence), requestHash)
        return try AES.GCM.open(box, using: key, authenticating: aad)
    }
}
#endif
