// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest

/// What the sources must hold for sealing to stay switched off and test-only where it is:
/// the key store's double only in tests, every salt- or nonce-taking entry only in debug
/// builds and called only from tests, no keychain call, and the plain writer debug-only.
final class SealSourceTests: XCTestCase {
    static let repository = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// The Swift files under `folder`, keyed by their path from the repository. Both the
    /// folder and every file are resolved the same way, so a checkout reached through a
    /// symbolic link gives the same keys.
    static func swiftFiles(under folder: String, in repository: URL = repository) throws -> [String: String] {
        let root = repository.appendingPathComponent(folder).resolvingSymlinksInPath()
        var out: [String: String] = [:]
        let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        while let url = walker?.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            let path = url.resolvingSymlinksInPath().path
            guard path.hasPrefix(root.path + "/") else { throw CocoaError(.fileReadInvalidFileName) }
            out[folder + "/" + path.dropFirst(root.path.count + 1)] = try String(contentsOf: url, encoding: .utf8)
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
        // The shared custody implementation can run against fixture items. No product
        // constructs it or supplies item storage until the provisioned store qualifies.
        let custody = "Sources/VaporMacCore/Speech/Seal/DeviceAudioKeyStore.swift"
        for (path, text) in sources {
            if text.contains(": AudioKeyStore") || text.contains(", AudioKeyStore") {
                XCTAssertEqual(path, custody)
            }
            XCTAssertFalse(text.contains("DeviceAudioKeyStore("), path)
            XCTAssertFalse(text.contains(": DeviceAudioKeyItems") || text.contains(", DeviceAudioKeyItems"), path)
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

    /// A declaration: its modifiers, its name, and its parameters' labels and names.
    struct Declaration: Equatable {
        var modifiers: String
        var name: String
        var parameters: [String]
        var isPrivate: Bool { modifiers.contains("private") }
    }

    /// Every `func` and `init` in `text`, with the labels and names of its parameters,
    /// whatever their spelling or line breaks.
    static func declarations(in text: String) -> [Declaration] {
        let pattern = #"(?m)^[ \t]*((?:(?:public|internal|fileprivate|private|open|static|class|convenience|final|mutating|nonisolated|@[A-Za-z_]+)\s+)*)(func\s+[A-Za-z_][A-Za-z0-9_]*|init[?!]?)\s*(?:<[^>]*>)?\s*\(([^{]*?)\)\s*(?:throws|rethrows|async|->|\{|where)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { match in
            let list = ns.substring(with: match.range(at: 3))
            var parameters: [String] = []
            var depth = 0, current = ""
            for character in list {
                if "([<".contains(character) { depth += 1 }
                if ")]>".contains(character) { depth -= 1 }
                if character == ",", depth == 0 {
                    parameters.append(current)
                    current = ""
                } else {
                    current.append(character)
                }
            }
            if !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { parameters.append(current) }
            let names = parameters.map { $0.split(separator: ":").first.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
            return Declaration(modifiers: ns.substring(with: match.range(at: 1)), name: ns.substring(with: match.range(at: 2)), parameters: names)
        }
    }

    /// True when a parameter's label or name says it takes a salt, a nonce, or an IV.
    static func takesSaltOrNonce(_ declaration: Declaration) -> Bool {
        declaration.parameters.contains { names in
            names.split(separator: " ").contains { $0.range(of: "salt|nonce|^iv$|^iv[A-Z]|initializationvector", options: [.regularExpression, .caseInsensitive]) != nil }
        }
    }

    /// The proof is structural. Outside `#if AUDIO_SEAL_TEST_SALT`, which the package
    /// defines for debug builds only:
    /// - no declaration in any source that imports CryptoKit takes a salt, nonce, or IV,
    ///   whatever its spelling, unless it is private to its file, or is `fileKey`, the
    ///   derivation, whose only calls pass the salt of a header being read or of the
    ///   private initialiser;
    /// - the writer's salt-taking initialiser is called once, from the initialiser that
    ///   draws its salt from the system generator;
    /// - AES-GCM sealing and HKDF appear only in the sealer, twice and once: the key file's
    ///   wrap with a fresh random nonce, and the writer with the nonce of its own index.
    func testSaltTakingEntriesAreTestBuildOnly() throws {
        let sources = try Self.swiftFiles(under: "Sources")
        let sealPath = "Sources/VaporMacCore/Speech/Seal/AudioSeal.swift"
        let seal = try XCTUnwrap(sources[sealPath])
        var flagged: [String] = []
        for (path, text) in sources where path.hasPrefix("Sources/VaporMacCore/Speech/") && text.contains("import CryptoKit") {
            let outside = Self.linesOutside("AUDIO_SEAL_TEST_SALT", in: text).joined(separator: "\n")
            for declaration in Self.declarations(in: outside) where Self.takesSaltOrNonce(declaration) && !declaration.isPrivate {
                if path == sealPath, declaration.name == "func fileKey", declaration.parameters == ["recordingKey", "salt"] { continue }
                flagged.append("\(path): \(declaration.name)(\(declaration.parameters))")
            }
            XCTAssertTrue(path == sealPath || !(outside.contains("AES.GCM.seal(") || outside.contains("HKDF<") || outside.contains("ChaChaPoly")),
                          "\(path) seals or derives outside the sealer")
            XCTAssertTrue(path == sealPath || !outside.contains("fileKey("), "\(path) derives a file key")
        }
        XCTAssertEqual(flagged, [])
        let outside = Self.linesOutside("AUDIO_SEAL_TEST_SALT", in: seal).joined(separator: "\n")
        XCTAssertEqual(outside.components(separatedBy: "AES.GCM.seal(").count - 1, 2)
        XCTAssertEqual(outside.components(separatedBy: "HKDF<").count - 1, 1)
        XCTAssertEqual(outside.components(separatedBy: "nonce: AES.GCM.Nonce())").count - 1, 1, "the wrap draws a random nonce")
        XCTAssertTrue(outside.contains("AES.GCM.Nonce(data: AudioSealLayout.nonce(prefix: prefix, index: index, final: final))"))
        // fileKey's calls: a header being read, and the private initialiser's own salt.
        XCTAssertEqual(outside.components(separatedBy: "fileKey(recordingKey:").count - 1, 3, "its declaration and two calls")
        XCTAssertEqual(outside.components(separatedBy: "AudioSeal.fileKey(recordingKey: key, salt: header.salt)").count - 1, 1)
        XCTAssertEqual(outside.components(separatedBy: "AudioSeal.fileKey(recordingKey: key, salt: salt)").count - 1, 1)
        // The salt-taking initialiser: private to the file, called once outside the
        // condition, from the initialiser that draws its salt.
        let saltInits = Self.declarations(in: outside).filter { $0.name == "init" && $0.parameters.contains("salt") }
        XCTAssertEqual(saltInits.count, 1)
        XCTAssertTrue(saltInits.allSatisfy(\.isPrivate))
        let calling = outside.components(separatedBy: "self.init(fields: fields, salt: salt,")
        XCTAssertEqual(calling.count - 1, 1)
        let drawing = try XCTUnwrap(calling.first?.components(separatedBy: "init(fields: AudioSealFields, key: SymmetricKey, recording: String)").last)
        XCTAssertTrue(drawing.contains("SystemRandomNumberGenerator()"))
        XCTAssertFalse(drawing.contains("func "), "the call is in the drawing initialiser's own body")
        // Only the sealer and tests use the condition.
        for (path, text) in sources where path != sealPath {
            XCTAssertFalse(text.contains("AUDIO_SEAL_TEST_SALT") || text.contains("testSalt"), path)
        }
        // The condition is defined for debug only, in both manifests, and in no other way.
        for manifest in ["Package.swift", "Package@swift-6.0.swift"] {
            let text = try String(contentsOf: Self.repository.appendingPathComponent(manifest), encoding: .utf8)
            XCTAssertTrue(text.contains(#".define("AUDIO_SEAL_TEST_SALT", .when(configuration: .debug))"#), manifest)
            XCTAssertEqual(text.components(separatedBy: "AUDIO_SEAL_TEST_SALT").count - 1, 1, manifest)
            XCTAssertFalse(text.contains("unsafeFlags"), manifest)
        }
    }

    /// A checkout reached through a symbolic link is read with the same keys.
    func testTheScanReadsASymlinkedCheckout() throws {
        let link = FileManager.default.temporaryDirectory.appendingPathComponent("seal-scan-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: Self.repository)
        defer { try? FileManager.default.removeItem(at: link) }
        let direct = try Self.swiftFiles(under: "Sources/VaporMacCore/Speech/Seal")
        let linked = try Self.swiftFiles(under: "Sources/VaporMacCore/Speech/Seal", in: link)
        XCTAssertEqual(Set(linked.keys), Set(direct.keys))
        XCTAssertNotNil(linked["Sources/VaporMacCore/Speech/Seal/AudioSeal.swift"])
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
        let planted = """
        public static func seal(_ plaintext: [UInt8],
                                withSalt chosen: [UInt8]) throws -> [UInt8] { [] }
        init(iv: [UInt8]) {}
        public convenience init(fields: AudioSealFields, fixedNonceBytes bytes: [UInt8]) throws { }
        fileprivate init(fields: AudioSealFields, salt: [UInt8]) {}
        public func segment(_ plaintext: [UInt8]) throws -> [UInt8] { [] }
        """
        let flagged = Self.declarations(in: planted).filter { Self.takesSaltOrNonce($0) && !$0.isPrivate }.map(\.name)
        XCTAssertEqual(flagged, ["func seal", "init", "init"])
        let guarded = "#if DEBUG\nstatic let a = 1\n#endif\npublic init(fields: AudioSealFields, testSalt salt: [UInt8])\n"
        XCTAssertEqual(Self.linesOutside("DEBUG", in: guarded).filter { $0.contains("testSalt") }.count, 1)
        XCTAssertEqual(Self.linesOutside("AUDIO_SEAL_TEST_SALT", in: "#if AUDIO_SEAL_TEST_SALT\n#if os(macOS)\nx\n#endif\n#endif\ny").filter { !$0.isEmpty },
                       ["y"])
    }
}
