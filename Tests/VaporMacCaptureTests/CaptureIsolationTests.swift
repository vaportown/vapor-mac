// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporSpeechCore

/// Chunked capture is unreachable in the shipped configuration, and no code of this slice
/// finds a real folder or reads a setting by itself. The checks read the sources as Swift
/// tokens (comments dropped, string literals kept apart), and each is shown to catch a
/// planted violation.
final class CaptureIsolationTests: XCTestCase {
    // MARK: The default configuration

    /// Every entry point refuses before it touches a file, the microphone, a lock, an
    /// observer, or a power assertion; dropping the capture touches nothing either.
    func testTheShippedSwitchReachesNothing() throws {
        XCTAssertFalse(ChunkedCaptureSwitch.off.isOn)
        let files = MemoryFileSystem()
        var rig: CaptureRig? = CaptureRig(files: files, switch: .off)
        let source = rig!.source, power = rig!.power, events = rig!.events, disk = rig!.disk
        XCTAssertThrowsError(try rig!.capture.start(id: "rec_01JOFF")) { XCTAssertEqual($0 as? CaptureError, .switchedOff) }
        XCTAssertThrowsError(try rig!.capture.open(id: "rec_01JOFF")) { XCTAssertEqual($0 as? CaptureError, .switchedOff) }
        XCTAssertThrowsError(try rig!.capture.resume()) { XCTAssertEqual($0 as? CaptureError, .switchedOff) }
        XCTAssertThrowsError(try rig!.capture.discard(confirmed: true)) { XCTAssertEqual($0 as? CaptureError, .switchedOff) }
        rig!.capture.pump()
        rig!.capture.pause(.toggle)
        rig!.capture.finish()
        rig!.capture.shutdown()
        rig = nil
        XCTAssertThrowsError(try RecordingRecovery.scan(.off, files: files, device: "dev")) { XCTAssertEqual($0 as? CaptureError, .switchedOff) }
        XCTAssertThrowsError(try RecordingRecovery.markInterrupted(.off, id: "rec_01JOFF", files: files, device: "dev", clock: StubClock()))
        XCTAssertThrowsError(try RecordingRecovery.recover(.off, id: "rec_01JOFF", files: files, device: "dev", clock: StubClock()))
        XCTAssertThrowsError(try RecordingRecovery.discard(.off, id: "rec_01JOFF", confirmed: true, files: files, device: "dev", clock: StubClock()))
        XCTAssertThrowsError(try LegacyDictationMigration.migrate(.off, legacy: files, recordings: files, device: "dev", clock: StubClock()))
        XCTAssertNil(POSIXCaptureFileSystem(.off, root: "/nonexistent-capture-root"))
        XCTAssertEqual(files.operations, 0, "no file was touched")
        XCTAssertTrue(files.touched.isEmpty)
        XCTAssertEqual(source.starts + source.stops, 0, "the microphone was never touched")
        XCTAssertEqual(power.holds, 0)
        XCTAssertFalse(events.observing)
        XCTAssertEqual(disk.reads, 0)
    }

    /// A path that could leave the root is not a path.
    func testAPathCannotLeaveItsRoot() {
        XCTAssertNil(CapturePath([".."]))
        XCTAssertNil(CapturePath(["a/b"]))
        XCTAssertNil(CapturePath(["."]))
        XCTAssertNil(CapturePath([""]))
        XCTAssertNil(CapturePath(["a\u{0}"]))
        XCTAssertNil(CapturePath.root.appending(".."))
        XCTAssertNil(RecordingFolder.folder("../rec_x"))
        XCTAssertNil(RecordingFolder.folder("rec_"))
        XCTAssertNotNil(RecordingFolder.folder("rec_01J"))
        XCTAssertNil(POSIXCaptureFileSystem(CaptureRig.on, root: "relative/path"))
        XCTAssertNil(POSIXCaptureFileSystem(CaptureRig.on, root: "/a/../b"))
    }

    /// A whole session names only its own recording's folder.
    func testASessionNamesOnlyItsOwnFolder() throws {
        let files = MemoryFileSystem()
        let rig = CaptureRig(files: files)
        try rig.capture.start(id: "rec_01JOWN")
        rig.feed(TestAudio.loud(TestAudio.seconds(3)))
        rig.capture.finish()
        for path in files.touched where path != .root {
            XCTAssertEqual(path.components.first, "rec_01JOWN", path.description)
        }
    }

    // MARK: The source checks

    // The inputs are immutable during an XCTest run. Planted violations replace only the
    // changed files in their own copy of the token dictionary.
    private static let sources = Result { try readSources() }
    private static let lexedSources = sources.map { $0.mapValues(SwiftTokens.lex) }

    func testTheSourcesPassEveryCheck() throws {
        let sources = try Self.sources.get()
        XCTAssertGreaterThan(sources.count, 50, "the sources were found")
        XCTAssertNotNil(sources[Self.switchFile])
        XCTAssertGreaterThanOrEqual(sources.keys.filter(Self.isSlice).count, 9)
        XCTAssertEqual(Self.violations(lexed: try Self.lexedSources.get()), [])
    }

    /// The recordings' data root is resolved outside the slice, from the password database,
    /// and the slice names it in one file only: the identity the service names and the app
    /// compares, never a folder handed to a file system.
    func testTheDataRootIsNamedOnlyForTheIdentity() throws {
        let lexed = try Self.lexedSources.get()
        // Every file in Sources, not only the slice's, so an alias elsewhere cannot carry the name in.
        let naming = lexed.filter { $0.value.wordSet.contains("SpeechDataRoot") }.keys.sorted()
        XCTAssertEqual(naming, ["Sources/VaporMacCore/Speech/SpeechDataRoot.swift", "Sources/VaporSpeechXPC/SpeechProcessIdentity.swift"])
        XCTAssertFalse(Self.isSlice("Sources/VaporMacCore/Speech/SpeechDataRoot.swift"))
        let own = try XCTUnwrap(lexed["Sources/VaporMacCore/Speech/SpeechDataRoot.swift"])
        XCTAssertFalse(own.wordSet.contains("typealias"), "no alias of it is declared beside it either")
    }

    // MARK: The release gate

    /// The switch cannot be turned on in a release build before the manifest's reader and
    /// writer know what such a build writes: the app's going (`app_gone`, `app_back`), the
    /// input device (`input`), and the pauses for a quit, a loss, and a user switch. An older
    /// reader takes an unknown name as a damaged line, so a release that can write these must
    /// not come before one that reads them. Whenever the switch file holds an on value outside
    /// `#if DEBUG`, the round trips below must hold; they are also checked every run.
    func testAnOnSwitchOutsideDebugNeedsTheManifestAdditions() throws {
        let source = try XCTUnwrap(try Self.sources.get()[Self.switchFile])
        // The switch on outside DEBUG: the manifest additions are required.
        if Self.isOnOutsideDebug(source) { Self.assertManifestAdditions() }
        Self.assertManifestAdditions()
        XCTAssertFalse(Self.isOnOutsideDebug(source), "the shipped switch is off")
        // The detector sees an on value outside DEBUG, however it gets there.
        let planted = [
            source.replacingOccurrences(of: "ChunkedCaptureSwitch(isOn: false)", with: "ChunkedCaptureSwitch(isOn: true)"),
            source.replacingOccurrences(of: "#if DEBUG", with: "#if RELEASE"),
            source.replacingOccurrences(of: "#endif", with: "#else\n    static let shipped = ChunkedCaptureSwitch(isOn: true)\n    #endif"),
        ]
        for text in planted {
            XCTAssertNotEqual(text, source)
            XCTAssertTrue(Self.isOnOutsideDebug(text), text)
        }
    }

    /// Whether `source` holds `true` anywhere a release build compiles: outside every
    /// `#if DEBUG` branch (an `#else` of one is outside it).
    static func isOnOutsideDebug(_ source: String) -> Bool {
        let tokens = SwiftTokens.lex(source).code
        var branches: [Bool] = []
        for (index, token) in tokens.enumerated() {
            switch token {
            case .directive("#if"):
                branches.append(index + 1 < tokens.count && tokens[index + 1] == .word("DEBUG"))
            case .directive("#elseif"), .directive("#else"):
                if !branches.isEmpty { branches[branches.count - 1] = false }
            case .directive("#endif"):
                if !branches.isEmpty { branches.removeLast() }
            case .word("true"):
                if !branches.contains(true) { return true }
            default:
                break
            }
        }
        return false
    }

    static func assertManifestAdditions(file: StaticString = #filePath, line: UInt = #line) {
        let identity = ManifestIdentity("rec_01JRELEASE")
        let events: [ManifestEvent] = AppGoneCause.allCases.flatMap { cause in
            RecordingHost.allCases.map { ManifestEvent.appGone(cause: cause, host: $0, sample: 16_000, serviceBuild: "48") }
        } + [.appBack(sample: 16_000, appBuild: "48", goneMs: 2_000), .input(uid: "BuiltInMicrophoneDevice"),
             .input(uid: ManifestInput.hashed(digestPrefix: [UInt8](repeating: 0xAB, count: 16))),
             .pause(.vaporQuit), .pause(.vaporQuitUnexpectedly), .pause(.serviceStopped), .pause(.sessionSwitched)]
        for event in events {
            let entry = ManifestEntry.event(event, atMs: 1_765_000_000_000)
            let bytes = ManifestLine.encode(entry, sequence: 4, identity: identity)
            XCTAssertEqual(ManifestLine.decode(bytes.dropLast(), identity: identity)?.entry, entry, "\(event)", file: file, line: line)
        }
        XCTAssertNotNil(RecordingPauseReason(rawValue: "appClosed"), "a manifest an earlier build wrote still reads", file: file, line: line)
    }

    /// Each planted violation is caught, alone, on top of the real sources: the five a
    /// review planted, the control, and more ways in.
    func testEveryPlantedViolationIsCaught() throws {
        let sources = try Self.sources.get()
        let lexed = try Self.lexedSources.get()
        let switchText = try XCTUnwrap(sources[Self.switchFile])
        let models = "Sources/VaporMacCore/Models.swift"
        let capture = "Sources/VaporMacCore/Speech/Capture/ChunkedCapture.swift"
        func adding(_ text: String, to file: String) -> [String: String] { [file: (sources[file] ?? "") + "\n" + text + "\n"] }
        func switchWith(_ member: String) -> [String: String] {
            [Self.switchFile: switchText.replacingOccurrences(of: "    /// The switch in every shipped configuration.",
                                                             with: member + "\n    /// The switch in every shipped configuration.")]
        }
        let fixtures: [String: [String: String]] = [
            "a public initialiser": [Self.switchFile: switchText.replacingOccurrences(of: "fileprivate init(isOn: Bool)", with: "public init(isOn: Bool)")],
            "a switch from the environment": switchWith(#"    public static let fromEnvironment = ChunkedCaptureSwitch(isOn: getenv("VAPOR_CAPTURE") != nil)"#),
            "an on switch with no space": switchWith("    public static let on = ChunkedCaptureSwitch(isOn:true)"),
            "a typealias used from other core code": [
                "Sources/VaporMacCore/Speech/Capture/Alias.swift": "public typealias SpeechRecorder = ChunkedCapture\n",
            ].merging(adding("let recorderType: SpeechRecorder.Type? = nil", to: models)) { $1 },
            "a library folder lookup": adding("let library = FileManager.default.url(for: .libraryDirectory, in: .userDomainMask, appropriateFor: nil, create: false)", to: capture),
            "the control: an on switch in Models.swift": adding("let captureOn = ChunkedCaptureSwitch(isOn: true)", to: models),
            "an on switch through init": adding("let captureOn: ChunkedCaptureSwitch = .init(isOn: true)", to: models),
            "an extension adding a member": adding("extension ChunkedCaptureSwitch { static let always = off }", to: models),
            "the test hook outside its file": adding("let hook = ChunkedCaptureSwitch.onForTesting", to: models),
            "Codable on the switch": [Self.switchFile: switchText.replacingOccurrences(of: "Sendable, Equatable {", with: "Sendable, Equatable, Codable {")],
            "an environment read": adding(#"let flag = ProcessInfo.processInfo.environment["X"]"#, to: capture),
            "a defaults read": adding(#"let flag = UserDefaults.standard.bool(forKey: "x")"#, to: capture),
            "an argument read": adding("let flag = CommandLine.arguments.count", to: capture),
            "a home folder": adding("let home = NSHomeDirectory()", to: capture),
            "a search path": adding("let paths = NSSearchPathForDirectoriesInDomains(.cachesDirectory, .userDomainMask, true)", to: capture),
            "HOME as text": adding(#"let home = String(cString: getpwuid(getuid())!.pointee.pw_dir) + "HOME""#, to: capture),
            "an aliased defaults store": adding("typealias Store = UserDefaults", to: models)
                .merging(adding("let flag = Store.standard.bool(forKey: \"x\")", to: capture)) { $1 },
            "a capture type named in the app": adding("let offer: RecoveryOffer? = nil", to: "Sources/VaporApp/SettingsView.swift"),
            "a capture type named in the phone app": ["ios/Planted.swift": "let capture: ChunkedCapture? = nil\n"],
            "an argument read in the speech service": adding("let flag = CommandLine.arguments.count",
                                                             to: "Sources/VaporSpeech/SpeechServiceProcess.swift"),
            "an environment read in the speech service": adding(#"let flag = ProcessInfo.processInfo.environment["X"]"#,
                                                                to: "Sources/VaporSpeech/SpeechServiceProcess.swift"),
            "a defaults read in the app's door to the service": adding(#"let flag = UserDefaults.standard.bool(forKey: "x")"#, to: Self.doorFile),
            "an on switch in the app's door to the service": adding("let captureOn = ChunkedCaptureSwitch(isOn: true)", to: Self.doorFile),
            "the service's client named in the app outside its door": adding("let client: SpeechXPCClient? = nil", to: "Sources/VaporApp/PoolStore.swift"),
        ]
        for (name, overrides) in fixtures.sorted(by: { $0.key < $1.key }) {
            let planted = lexed.merging(overrides.mapValues(SwiftTokens.lex)) { $1 }
            XCTAssertFalse(Self.violations(lexed: planted).isEmpty, "not caught: \(name)")
        }
    }

    /// The tokenizer drops comments and keeps strings apart.
    func testTheTokenizerReadsSwift() {
        let tokens = SwiftTokens.lex(#"""
        // getenv("HOME")
        /* nested /* NSHomeDirectory() */ still a comment */
        let a = "getenv"; let b = #"raw "HOME""#
        let c = """
          url(for: x)
          """
        #if DEBUG
        """#)
        XCTAssertEqual(tokens.words, ["let", "a", "let", "b", "let", "c", "#if", "DEBUG"])
        XCTAssertEqual(tokens.strings, ["getenv", #"raw "HOME""#, "url(for: x)"])
    }

    // MARK: The rules

    static let switchFile = "Sources/VaporMacCore/Speech/Capture/CaptureSwitch.swift"
    static let sliceFolder = "Sources/VaporMacCore/Speech/Capture/"
    /// The sealer is part of the slice: it finds no folder and reads no setting either.
    static let sealFolder = "Sources/VaporMacCore/Speech/Seal/"
    /// The speech service's XPC client and codec, and its executable: the process, the service
    /// side of the connection, the Mac's capture adapters, and the recorder choice. They drive
    /// the core: they find no folder and read no setting, argument, or environment variable.
    static let serviceFolder = "Sources/VaporSpeechXPC/"
    static let serviceProcessFolder = "Sources/VaporSpeech/"
    /// The app's one door to the speech service. It is held to the slice's rules, and its own
    /// types are the only ones the rest of the app may name: they connect to nothing while the
    /// switch is off.
    static let doorFile = "Sources/VaporApp/SpeechServiceLink.swift"

    static func isSlice(_ path: String) -> Bool {
        path.hasPrefix(sliceFolder) || path.hasPrefix(sealFolder) || path.hasPrefix(serviceFolder) || path.hasPrefix(serviceProcessFolder)
            || path == doorFile
    }

    /// The switch file's code, token by token: one stored `Bool`, a `fileprivate` initialiser,
    /// `.off`, and the debug-only test hook. No conformance beyond `Sendable` and `Equatable`.
    static let pinnedSwitch = """
    public struct ChunkedCaptureSwitch: Sendable, Equatable {
        public let isOn: Bool
        fileprivate init(isOn: Bool) {
            self.isOn = isOn
        }
        public static let off = ChunkedCaptureSwitch(isOn: false)
        #if DEBUG
        static let onForTesting = ChunkedCaptureSwitch(isOn: true)
        #endif
    }
    """

    /// Words the slice must never use: every folder lookup, environment, defaults, and
    /// argument read.
    static let forbiddenWords: Set<String> = [
        "NSSearchPathForDirectoriesInDomains", "NSHomeDirectory", "NSHomeDirectoryForUser", "homeDirectoryForCurrentUser", "homeDirectory",
        "NSTemporaryDirectory", "temporaryDirectory", "getpwuid", "getpwnam", "getpwuid_r", "getpwnam_r", "NSUserName", "NSFullUserName",
        "libraryDirectory", "documentDirectory", "cachesDirectory", "applicationSupportDirectory", "userDomainMask", "currentDirectoryPath",
        "getenv", "secure_getenv", "setenv", "environ", "environment", "UserDefaults", "NSUserDefaults", "CFPreferencesCopyAppValue",
        "CommandLine", "arguments", "NSUbiquitousKeyValueStore", "AppStorage",
    ]
    static let forbiddenStrings: Set<String> = ["HOME", "TMPDIR", "TMP", "USER", "LOGNAME"]

    static func violations(lexed: [String: SwiftTokens]) -> [String] {
        var found: [String] = []
        // 1. The switch file is exactly the pinned code.
        if lexed[switchFile]?.code != SwiftTokens.lex(pinnedSwitch).code { found.append("\(switchFile) is not the pinned switch") }
        // Type aliases anywhere, as (alias, words on its right-hand side).
        var aliases: [(name: String, rhs: Set<String>)] = []
        for tokens in lexed.values { aliases += tokens.typealiases }
        func closure(_ start: Set<String>) -> Set<String> {
            var names = start
            var grew = true
            while grew {
                grew = false
                for alias in aliases where !names.contains(alias.name) && !alias.rhs.isDisjoint(with: names) {
                    names.insert(alias.name)
                    grew = true
                }
            }
            return names
        }
        // 2. Only the switch file makes a switch, names the hook, or extends the type.
        let switchNames = closure(["ChunkedCaptureSwitch"])
        let switchWords = switchNames.union(["onForTesting", "isOn"])
        for (path, tokens) in lexed where path != switchFile && !tokens.wordSet.isDisjoint(with: switchWords) {
            let t = tokens.code
            for i in t.indices {
                guard case .word(let word) = t[i] else { continue }
                let next = i + 1 < t.count ? t[i + 1] : nil
                if switchNames.contains(word), next == .punct("(") { found.append("\(path) makes a switch") }
                if word == "onForTesting" { found.append("\(path) names the test hook") }
                if word == "extension", i + 1 < t.count, case .word(let type) = t[i + 1], switchNames.contains(type) {
                    found.append("\(path) extends the switch")
                }
                // `isOn:` as an argument of the switch's initialiser, however it is spelled.
                if word == "isOn", next == .punct(":"), i >= 2, t[i - 1] == .punct("("), case .word(let callee) = t[i - 2],
                   switchNames.contains(callee) || ["init", "Self"].contains(callee) {
                    found.append("\(path) passes isOn: to an initialiser")
                }
                if isSlice(path), word == "isOn", next == .punct(":") { found.append("\(path) labels isOn:") }
            }
        }
        // 3. No code outside the slice names a capture type or an alias of one.
        var declared: Set<String> = []
        for (path, tokens) in lexed where isSlice(path) && path != doorFile { declared.formUnion(tokens.topLevelTypes) }
        let captureNames = closure(declared)
        for (path, tokens) in lexed where !isSlice(path) {
            for word in tokens.wordSet.intersection(captureNames) { found.append("\(path) names \(word)") }
        }
        // 4. The slice finds no folder and reads no setting by itself.
        let forbidden = closure(forbiddenWords)
        for (path, tokens) in lexed where isSlice(path) {
            let t = tokens.code
            for i in t.indices {
                switch t[i] {
                case .word(let word):
                    if forbidden.contains(word) { found.append("\(path) uses \(word)") }
                    if ["url", "urls"].contains(word), i + 2 < t.count, t[i + 1] == .punct("("), t[i + 2] == .word("for") {
                        found.append("\(path) looks up a folder")
                    }
                case .string(let text):
                    if forbiddenStrings.contains(text) || text.hasPrefix("~") || text.contains("Library/") || text.contains("Application Support") {
                        found.append("\(path) names \(text)")
                    }
                case .punct, .directive:
                    break
                }
            }
        }
        return found.sorted()
    }

    /// The Swift sources of the app, the core, and the phone app, by path from the
    /// repository's root.
    private static func readSources() throws -> [String: String] {
        let repository = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        var out: [String: String] = [:]
        for folder in ["Sources", "ios"] {
            let root = repository.appendingPathComponent(folder)
            guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in walker where url.pathExtension == "swift" {
                let path = url.resolvingSymlinksInPath().path
                let relative = String(path.dropFirst(repository.resolvingSymlinksInPath().path.count + 1))
                out[relative] = try String(contentsOf: url, encoding: .utf8)
            }
        }
        return out
    }
}

/// Swift source as tokens: words (identifiers and keywords, with `#if` and the like kept
/// whole), string literals, and punctuation. Comments, nested ones included, are dropped.
struct SwiftTokens {
    enum Token: Equatable {
        case word(String)
        case string(String)
        case punct(String)
        case directive(String)
    }

    /// Every token, a newline kept (once) where lines end.
    let all: [Token]
    /// Every word, once.
    let wordSet: Set<String>

    /// `typealias Name = ...`: the name and the words up to the end of its line.
    let typealiases: [(name: String, rhs: Set<String>)]
    /// Types declared at the top level: `struct`, `class`, `enum`, `protocol`, `actor`, and
    /// `typealias` names outside any braces.
    let topLevelTypes: Set<String>

    init(all: [Token]) {
        self.all = all
        wordSet = Set(all.compactMap { if case .word(let word) = $0 { return word } else { return nil } })
        typealiases = wordSet.contains("typealias") ? Self.typealiases(all) : []
        topLevelTypes = Self.topLevelTypes(all)
    }

    /// The tokens without newlines.
    var code: [Token] { all.filter { $0 != .punct("\n") } }

    var words: [String] {
        all.compactMap {
            switch $0 {
            case .word(let word): return word
            case .directive(let word): return word
            default: return nil
            }
        }
    }

    var strings: [String] { all.compactMap { if case .string(let text) = $0 { return text } else { return nil } } }

    private static func typealiases(_ all: [Token]) -> [(name: String, rhs: Set<String>)] {
        var out: [(name: String, rhs: Set<String>)] = []
        for i in all.indices where all[i] == .word("typealias") {
            guard i + 2 < all.count, case .word(let name) = all[i + 1], all[i + 2] == .punct("=") else { continue }
            var rhs: Set<String> = []
            var j = i + 3
            while j < all.count, all[j] != .punct("\n") {
                if case .word(let word) = all[j] { rhs.insert(word) }
                j += 1
            }
            out.append((name, rhs))
        }
        return out
    }

    private static func topLevelTypes(_ all: [Token]) -> Set<String> {
        var out: Set<String> = []
        var depth = 0
        for i in all.indices {
            switch all[i] {
            case .punct("{"): depth += 1
            case .punct("}"): depth -= 1
            case .word(let word) where depth == 0 && ["struct", "class", "enum", "protocol", "actor", "typealias"].contains(word):
                if i + 1 < all.count, case .word(let name) = all[i + 1] { out.insert(name) }
            default: break
            }
        }
        return out
    }

    static func lex(_ text: String) -> SwiftTokens {
        let c = Array(text.unicodeScalars)
        var out: [Token] = []
        var i = 0
        func isWordStart(_ s: Unicode.Scalar) -> Bool { s == "_" || s.properties.isAlphabetic }
        func isWord(_ s: Unicode.Scalar) -> Bool { isWordStart(s) || ("0"..."9").contains(s) }
        func at(_ k: Int) -> Unicode.Scalar? { k < c.count ? c[k] : nil }
        while i < c.count {
            let s = c[i]
            if s == "/", at(i + 1) == "/" {
                while i < c.count, c[i] != "\n" { i += 1 }
            } else if s == "/", at(i + 1) == "*" {
                var depth = 0
                repeat {
                    if c[i] == "/", at(i + 1) == "*" { depth += 1; i += 2 } else if c[i] == "*", at(i + 1) == "/" { depth -= 1; i += 2 } else { i += 1 }
                } while depth > 0 && i < c.count
            } else if s == "#" || s == "\"" {
                // A string, raw (`#"..."#`) or not, single or multi-line; or a directive.
                var hashes = 0
                var k = i
                while at(k) == "#" { hashes += 1; k += 1 }
                if at(k) != "\"" {
                    var j = i + 1
                    while j < c.count, isWord(c[j]) { j += 1 }
                    out.append(.directive(String(String.UnicodeScalarView(c[i..<j]))))
                    i = max(j, i + 1)
                    continue
                }
                let multi = at(k + 1) == "\"" && at(k + 2) == "\""
                k += multi ? 3 : 1
                if multi, at(k) == "\n" { k += 1 }
                let close = String(repeating: "\"", count: multi ? 3 : 1) + String(repeating: "#", count: hashes)
                let closeScalars = Array(close.unicodeScalars)
                var body: [Unicode.Scalar] = []
                while k < c.count {
                    if hashes == 0, c[k] == "\\", k + 1 < c.count {
                        body.append(c[k + 1])
                        k += 2
                        continue
                    }
                    if Array(c[k..<min(c.count, k + closeScalars.count)]) == closeScalars { k += closeScalars.count; break }
                    body.append(c[k])
                    k += 1
                }
                var string = String(String.UnicodeScalarView(body))
                if multi {
                    // The closing delimiter's indentation is the literal's, and the newline
                    // before it is not part of it.
                    let lines = string.split(separator: "\n", omittingEmptySubsequences: false)
                    let indent = lines.last.map { $0.prefix { $0 == " " }.count } ?? 0
                    string = lines.dropLast().map { String($0.dropFirst(min(indent, $0.prefix { $0 == " " }.count))) }.joined(separator: "\n")
                }
                out.append(.string(string))
                i = k
            } else if s == "`" {
                var j = i + 1
                while j < c.count, c[j] != "`" { j += 1 }
                out.append(.word(String(String.UnicodeScalarView(c[(i + 1)..<min(j, c.count)]))))
                i = j + 1
            } else if isWordStart(s) {
                var j = i
                while j < c.count, isWord(c[j]) { j += 1 }
                out.append(.word(String(String.UnicodeScalarView(c[i..<j]))))
                i = j
            } else if s == "\n" {
                if out.last != .punct("\n") { out.append(.punct("\n")) }
                i += 1
            } else if s == " " || s == "\t" || s == "\r" {
                i += 1
            } else {
                out.append(.punct(String(s)))
                i += 1
            }
        }
        return SwiftTokens(all: out)
    }
}
