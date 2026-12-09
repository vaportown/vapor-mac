import Foundation
import XCTest

/// What the sources must hold for sealing to stay switched off and test-only where it is:
/// the key store's double only in tests, every salt- or nonce-taking entry only in debug
/// builds and called only from tests, no keychain call, and the plain writer debug-only.
final class SealSourceTests: XCTestCase {
    static let repository = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static func swiftFiles(under folder: String) throws -> [String: String] {
        let root = repository.appendingPathComponent(folder)
        var out: [String: String] = [:]
        let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        while let url = walker?.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            out[String(url.path.dropFirst(repository.path.count + 1))] = try String(contentsOf: url, encoding: .utf8)
        }
        return out
    }

    /// The lines of `text` outside every `#if <condition>` … `#endif` block, nested blocks
    /// counted, `#else` branches treated as outside.
    static func linesOutside(_ condition: String, in text: String) -> [String] {
        var depth = 0, inside: [Bool] = [], out: [String] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#if ") {
                depth += 1
                inside.append(trimmed == "#if \(condition)")
                continue
            }
            if trimmed.hasPrefix("#else") || trimmed.hasPrefix("#elseif") {
                if !inside.isEmpty { inside[inside.count - 1] = false }
                continue
            }
            if trimmed.hasPrefix("#endif") {
                depth -= 1
                _ = inside.popLast()
                continue
            }
            if !inside.contains(true) { out.append(String(line)) }
        }
        return out
    }

    func testTheKeyStoreDoubleExistsOnlyInTests() throws {
        let sources = try Self.swiftFiles(under: "Sources")
        XCTAssertFalse(sources.isEmpty)
        for (path, text) in sources {
            XCTAssertFalse(text.contains("InMemoryAudioKeyStore"), path)
        }
        // Nothing in the product conforms to the key store's interface.
        for (path, text) in sources where text.contains(": AudioKeyStore") || text.contains(", AudioKeyStore") {
            XCTFail("\(path) implements AudioKeyStore")
        }
        let tests = try Self.swiftFiles(under: "Tests")
        XCTAssertTrue(tests.contains { $0.value.contains("final class InMemoryAudioKeyStore: AudioKeyStore") })
    }

    /// No keychain call anywhere in the speech code.
    func testTheSpeechCodeNeverCallsTheKeychain() throws {
        for (path, text) in try Self.swiftFiles(under: "Sources") where path.contains("/Speech/") {
            for word in ["SecItem", "kSec", "SecKey", "SecAccessControl", "LAContext", "Security", "LocalAuthentication"] {
                let named = text.range(of: "(?<![A-Za-z0-9_])" + word + "(?![a-z])", options: .regularExpression) != nil
                XCTAssertFalse(named, "\(path) names \(word)")
            }
        }
    }

    /// Every entry that takes a salt or a nonce is inside `#if AUDIO_SEAL_TEST_SALT`, which the
    /// package defines for debug builds only, and only tests call one.
    func testSaltTakingEntriesAreTestBuildOnly() throws {
        let seal = try Self.swiftFiles(under: "Sources/VaporMacCore/Speech/Seal")
        XCTAssertEqual(seal.count, 2)
        let patterns = ["testSalt", "salt: [UInt8], key:", "nonce: [UInt8]) throws"]
        var foundInside = 0
        for (path, text) in seal {
            let outside = Self.linesOutside("AUDIO_SEAL_TEST_SALT", in: text)
            for line in outside where !line.contains("private") && (line.contains("public") || line.contains("static func") || line.contains("init(")) {
                for pattern in patterns where line.contains(pattern) { XCTFail("\(path): \(line) is outside the test condition") }
            }
            foundInside += patterns.map { pattern in text.components(separatedBy: pattern).count - 1 }.reduce(0, +)
        }
        XCTAssertGreaterThanOrEqual(foundInside, 3, "the three known-answer entries exist")
        // The writer's own salt init is fileprivate, reached only by those entries and by
        // the init that draws its salt.
        let sealFile = try XCTUnwrap(seal["Sources/VaporMacCore/Speech/Seal/AudioSeal.swift"])
        XCTAssertTrue(sealFile.contains("fileprivate init(fields: AudioSealFields, salt: [UInt8]"))
        XCTAssertTrue(sealFile.contains("SystemRandomNumberGenerator"))
        // Only tests name the entries.
        for (path, text) in try Self.swiftFiles(under: "Sources") where !path.hasPrefix("Sources/VaporMacCore/Speech/Seal/") {
            XCTAssertFalse(text.contains("testSalt") || text.contains("AUDIO_SEAL_TEST_SALT"), path)
        }
        // The condition is defined for debug only, in both manifests, and in no other way.
        for manifest in ["Package.swift", "Package@swift-6.0.swift"] {
            let text = try String(contentsOf: Self.repository.appendingPathComponent(manifest), encoding: .utf8)
            XCTAssertTrue(text.contains(#".define("AUDIO_SEAL_TEST_SALT", .when(configuration: .debug))"#), manifest)
            XCTAssertEqual(text.components(separatedBy: "AUDIO_SEAL_TEST_SALT").count - 1, 1, manifest)
            XCTAssertFalse(text.contains("unsafeFlags"), manifest)
        }
    }

    /// The format 1 plain writer is compiled in debug builds only; a release build can seal
    /// or refuse, nothing else.
    func testThePlainWriterIsDebugOnly() throws {
        let text = try String(contentsOf: Self.repository.appendingPathComponent("Sources/VaporMacCore/Speech/Capture/SealedAudio.swift"),
                              encoding: .utf8)
        let outside = Self.linesOutside("DEBUG", in: text)
        XCTAssertFalse(outside.contains { $0.contains("plainForTesting") && !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") })
        XCTAssertTrue(text.contains("static let plainForTesting"))
        XCTAssertFalse(text.contains("public static let plainForTesting"))
    }

    /// The checks catch what they look for.
    func testTheChecksCatchAPlantedViolation() {
        let planted = "#if DEBUG\nstatic let a = 1\n#endif\npublic init(fields: AudioSealFields, testSalt salt: [UInt8])\n"
        XCTAssertEqual(Self.linesOutside("DEBUG", in: planted).filter { $0.contains("testSalt") }.count, 1)
        XCTAssertEqual(Self.linesOutside("AUDIO_SEAL_TEST_SALT", in: "#if AUDIO_SEAL_TEST_SALT\n#if os(macOS)\nx\n#endif\n#endif\ny").filter { !$0.isEmpty },
                       ["y"])
    }
}
