// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if canImport(CryptoKit)
import CryptoKit
import Foundation
import XCTest
@testable import VaporSpeechCore

/// The known-answer vectors: the fixture `scripts/speech-seal-vectors.py` computed with
/// Python's `cryptography` package, pinned by its SHA-256, reproduced byte for byte by the
/// Swift sealer through its known-answer entry, and opened again.
final class AudioSealVectorTests: XCTestCase {
    /// A vector changes only by a reviewed change to this pin.
    static let fixtureSHA256 = "9045ac27bc0d97c44488f7f45b1a56c091f21def50da72a1c441d49634d0b040"

    /// Values the design gives for the vectors, copied here so the fixture cannot drift from
    /// them: each file's SHA-256, and K1's bytes.
    static let pinnedFileSHA256 = [
        "V1": "af9705fc6b586e0710fcda23f632b3b6045ee8572c15c5aedf18a4875eead91b",
        "V2": "76866a1670feb89a8e92a206cc3dc2e91b9e59c2d43c146b968c745b62e496f7",
        "V3": "c8258bbe2f4254e73d8014cea38c0136d965a800f67a100bb58341e9efc1e0a8",
        "V4": "a2ba0246843c614972e718c4fa44364272dddd8a9395455e4c21d0ef2b7ac3b6",
        "V5": "d3f247377288a1c3af66cd6f59f399157ba81dbdbb1665c486dd3e1411514826",
        "K1": "296d790697c8dd3c9e33362bce233360d11e52eff319de4251ceaa22781cdd10",
    ]

    struct Fixture: Decodable {
        struct Fields: Decodable {
            let kind: UInt8, segment_size: Int, index: Int, first: Int, last: Int, rate: Int64, channels: Int, codec: UInt8, bits: Int
            let dek_id: String
        }
        struct Segment: Decodable {
            let index: Int, final: Int, plaintext_bytes: Int
            let nonce: String, ad: String, tag: String
        }
        struct Vector: Decodable {
            let name: String, salt_v: Int, fields: Fields, plaintext_bytes: Int
            let header: String, file_key: String, nonce_prefix: String
            let segments: [Segment]
            let file_bytes: Int, file_sha256: String
            let file: String?
        }
        struct KeyFile: Decodable {
            let kek_id: String, dek_id: String, nonce: String, ad: String, file: String, file_sha256: String
            let k2_recording: String, k2_fails: Bool
        }
        let computed_with: String, recording: String, recording_key: String, device_key: String
        let vectors: [Vector]
        let key_file: KeyFile
    }

    static func fixtureBytes() throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "seal-vectors-v1", withExtension: "json", subdirectory: "Fixtures"))
        return try Data(contentsOf: url)
    }

    static func hex(_ text: String) -> [UInt8] {
        var out: [UInt8] = []
        var iterator = text.utf8.makeIterator()
        func nibble(_ c: UInt8) -> UInt8 { c <= 0x39 ? c - 0x30 : c - 0x61 + 10 }
        while let high = iterator.next(), let low = iterator.next() { out.append(nibble(high) << 4 | nibble(low)) }
        return out
    }

    static func hex(_ bytes: some Sequence<UInt8>) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

    static func plaintext(_ count: Int) -> [UInt8] { (0..<count).map { UInt8($0 % 251) } }
    static func salt(_ v: Int) -> [UInt8] { (0..<32).map { UInt8((32 * v + $0) % 256) } }

    func testTheFixtureIsPinned() throws {
        let digest = SHA256.hash(data: try Self.fixtureBytes())
        XCTAssertEqual(Self.hex(digest), Self.fixtureSHA256, "a vector changes only by a reviewed change")
        let fixture = try JSONDecoder().decode(Fixture.self, from: Self.fixtureBytes())
        XCTAssertEqual(fixture.computed_with, "python cryptography 46.0.3")
        for vector in fixture.vectors { XCTAssertEqual(vector.file_sha256, Self.pinnedFileSHA256[vector.name], vector.name) }
        XCTAssertEqual(fixture.key_file.file_sha256, Self.pinnedFileSHA256["K1"])
        XCTAssertEqual(fixture.vectors.map(\.name), ["V1", "V2", "V3", "V4", "V5"])
        XCTAssertTrue(fixture.key_file.k2_fails)
    }

    #if AUDIO_SEAL_TEST_SALT
    /// V1 to V5: every intermediate value, then the whole file, then the plaintext back.
    func testSwiftReproducesEveryFileVector() throws {
        let fixture = try JSONDecoder().decode(Fixture.self, from: Self.fixtureBytes())
        let key = SymmetricKey(data: Self.hex(fixture.recording_key))
        XCTAssertEqual(fixture.recording_key, Self.hex(0..<32 as Range<UInt8>))
        for vector in fixture.vectors {
            let f = vector.fields
            let dek = try XCTUnwrap(AudioKeyId(hex: f.dek_id))
            let fields = AudioSealFields(kind: try XCTUnwrap(AudioSealKind(rawValue: f.kind)), segmentSize: f.segment_size, index: f.index,
                                         first: f.first, last: f.last, rate: f.rate, channels: f.channels,
                                         codec: try XCTUnwrap(AudioSealCodec(rawValue: f.codec)), bits: f.bits, dek: dek)
            XCTAssertTrue(fields.isWithinBounds, vector.name)
            let salt = Self.salt(vector.salt_v)
            XCTAssertEqual(Self.hex(AudioSealHeader(fields: fields, salt: salt).bytes), vector.header, "\(vector.name) header")
            let derived = AudioSeal.fileKey(recordingKey: key, salt: salt)
            XCTAssertEqual(derived.key.withUnsafeBytes { Self.hex($0) }, vector.file_key, "\(vector.name) file key")
            XCTAssertEqual(Self.hex(derived.prefix), vector.nonce_prefix, "\(vector.name) nonce prefix")
            let adPrefix = AudioSealLayout.associatedDataPrefix(header: Self.hex(vector.header), recording: fixture.recording)
            for segment in vector.segments {
                XCTAssertEqual(Self.hex(AudioSealLayout.nonce(prefix: derived.prefix, index: segment.index, final: segment.final == 1)), segment.nonce)
                XCTAssertEqual(Self.hex(AudioSealLayout.associatedData(prefix: adPrefix, index: segment.index, final: segment.final == 1)), segment.ad)
            }
            let plaintext = Self.plaintext(vector.plaintext_bytes)
            let sealed = try AudioSeal.seal(plaintext, fields: fields, salt: salt, key: key, recording: fixture.recording)
            XCTAssertEqual(sealed.count, vector.file_bytes, vector.name)
            XCTAssertEqual(Self.hex(SHA256.hash(data: sealed)), vector.file_sha256, "\(vector.name) file")
            if let whole = vector.file { XCTAssertEqual(Self.hex(sealed), whole, vector.name) }
            // Each tag, where it sits in the file.
            var at = AudioSealLayout.headerBytes
            for segment in vector.segments {
                at += segment.plaintext_bytes
                XCTAssertEqual(Self.hex(sealed[at..<(at + 16)]), segment.tag, "\(vector.name) tag \(segment.index)")
                at += 16
            }
            // The writer, segment by segment, gives the same bytes.
            let writer = try AudioSealWriter(fields: fields, testSalt: salt, key: key, recording: fixture.recording)
            var streamed = writer.headerBytes
            var offset = 0
            while plaintext.count - offset >= fields.segmentSize {
                streamed += try writer.segment(Array(plaintext[offset..<(offset + fields.segmentSize)]))
                offset += fields.segmentSize
            }
            streamed += try writer.finish(Array(plaintext[offset...]))
            XCTAssertEqual(streamed, sealed, vector.name)
            let opened = try AudioSeal.open(sealed, key: key, recording: fixture.recording).get()
            XCTAssertEqual(opened.state, .complete)
            XCTAssertEqual(opened.plaintext, plaintext, vector.name)
            XCTAssertEqual(opened.tornTailBytes, 0)
        }
    }

    /// K1 wraps the recording key byte for byte; K2, the same bytes for another recording,
    /// does not open.
    func testSwiftReproducesTheKeyFileVector() throws {
        let fixture = try JSONDecoder().decode(Fixture.self, from: Self.fixtureBytes())
        let k = fixture.key_file
        let device = SymmetricKey(data: Self.hex(fixture.device_key))
        let recordingKey = SymmetricKey(data: Self.hex(fixture.recording_key))
        let kek = try XCTUnwrap(AudioKeyId(hex: k.kek_id)), dek = try XCTUnwrap(AudioKeyId(hex: k.dek_id))
        XCTAssertEqual(Self.hex(AudioKeyFileLayout.associatedData(kek: kek, dek: dek, recording: fixture.recording)), k.ad)
        let wrapped = try AudioKeyFile.wrap(recordingKey, dek: dek, kek: kek, under: device, recording: fixture.recording, nonce: Self.hex(k.nonce))
        XCTAssertEqual(Self.hex(wrapped), k.file)
        let opened = try AudioKeyFile.unwrap(wrapped, recording: fixture.recording, deviceKey: device)
        XCTAssertEqual(opened.withUnsafeBytes { Array($0) }, recordingKey.withUnsafeBytes { Array($0) })
        XCTAssertThrowsError(try AudioKeyFile.unwrap(wrapped, recording: k.k2_recording, deviceKey: device)) {
            XCTAssertEqual($0 as? AudioSealFailure, .keyFile)
        }
        // Through the double, as the capture reaches it.
        let store = InMemoryAudioKeyStore()
        store.install(Self.hex(fixture.device_key), id: kek)
        let through = try store.unwrap(wrapped, recording: fixture.recording)
        XCTAssertEqual(through.dek, dek)
        XCTAssertEqual(through.kek, kek)
        XCTAssertThrowsError(try store.unwrap(wrapped, recording: k.k2_recording))
    }
    #endif

    /// A random wrap draws a new nonce each time; both open.
    func testEveryWrapHasItsOwnNonce() throws {
        let device = SymmetricKey(size: .bits256), key = SymmetricKey(size: .bits256)
        let kek = AudioKeyId([1, 2, 3, 4, 5, 6, 7, 8])!, dek = AudioKeyId([9, 9, 9, 9, 9, 9, 9, 9])!
        let wraps = try (0..<64).map { _ in try AudioKeyFile.wrap(key, dek: dek, kek: kek, under: device, recording: "rec_01J") }
        XCTAssertEqual(Set(wraps.map { Array($0[28..<40]) }).count, 64)
        for wrap in wraps { XCTAssertNoThrow(try AudioKeyFile.unwrap(wrap, recording: "rec_01J", deviceKey: device)) }
    }
}
#endif
