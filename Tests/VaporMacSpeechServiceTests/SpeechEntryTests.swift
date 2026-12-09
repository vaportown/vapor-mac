import Foundation
import XCTest
@testable import VaporMacCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Every way to start a recording, listed, and each refused unless it comes from the app the
/// person is using. The service's own entries are run; the rest of the repository is read as
/// source, so a new way in fails this test until it is listed here with its guard.
///
/// Out of this repository's reach, and checked where they live: the daemon's routes, the CLI's
/// verbs, trigger actions, and plugin hooks (none may start, resume, or extend a recording).
final class SpeechEntryTests: XCTestCase {
    private func pipeEnds() throws -> (read: Int32, write: Int32) {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { throw XCTSkip("no pipe") }
        return (ends[0], ends[1])
    }

    // MARK: The service's own entries

    func testEveryServiceEntryIsRefusedWithoutTheApp() throws {
        let folder = try TemporaryFolder(self)
        let configuration = SpeechServiceConfiguration(paths: SpeechServicePaths(stateFolder: folder.sub("state")))
        let clock = StubServiceClock()
        let recorder = StubRecorder()

        // 1. `Vapor --speech-service` started by anything but the app: no descriptor 3.
        let (closed, closedWrite) = try pipeEnds()
        _ = closeDescriptor(closed)
        _ = closeDescriptor(closedWrite)
        XCTAssertThrowsError(try SpeechServiceBoot.start(.onForTesting, configuration: configuration, descriptor: closed, verifier: StubVerifier(),
                                                         recorder: recorder, clock: clock)) {
            XCTAssertEqual($0 as? SpeechServiceStartFailure, .capability(.noDescriptor))
        }
        // 2. Started with a descriptor that carries no capability: a file, or an empty pipe.
        let (empty, emptyWrite) = try pipeEnds()
        _ = closeDescriptor(emptyWrite)
        XCTAssertThrowsError(try SpeechServiceBoot.start(.onForTesting, configuration: configuration, descriptor: empty, verifier: StubVerifier(),
                                                         recorder: recorder, clock: clock)) {
            XCTAssertEqual($0 as? SpeechServiceStartFailure, .capability(.short(0)))
        }
        XCTAssertEqual(folder.names(), [], "nothing was made: no folder, no socket")

        // 3. Started with a capability that no app presents: exits at 10 s, having served nothing.
        let (readEnd, writeEnd) = try pipeEnds()
        let capability = SpeechServiceCapability.mint()
        _ = capability.bytes.withUnsafeBytes { Glue.write(writeEnd, $0.baseAddress!, $0.count) }
        _ = closeDescriptor(writeEnd)
        let verifier = StubVerifier()
        let service = try SpeechServiceBoot.start(.onForTesting, configuration: configuration, descriptor: readEnd, verifier: verifier,
                                                  recorder: recorder, clock: clock)

        // 4. Peers that fail the code-signature check: another program, an unsigned one, a
        //    process signed by another team, one whose token cannot be read, another user.
        //    Each is closed with nothing sent.
        for refusal in [PeerRefusal.notTheApp(-67050), .notTheApp(-67062), .noCode(-67065), .noCredentials(22), .otherUser] {
            verifier.queue = [.refused(refusal)]
            let (peer, end) = try StubPeer.pair()
            service.adopt(descriptor: end)
            peer.send(.hello(version: 1, capability: capability.wireText))
            peer.send(.start(request: 1, recording: "rec_01JAGENT", mode: .meeting))
            service.step(timeoutMs: 0)
            XCTAssertEqual(peer.replies(), [], "\(refusal)")
            XCTAssertTrue(peer.closed)
            XCTAssertEqual(peer.bytesReceived, 0)
        }

        // 5. Peers that pass the check but do not present the capability: a command first, a
        //    wrong capability, `attach` before the app's `hello`.
        var other = SeededGenerator(state: 77)
        let attempts: [[SpeechAppRequest]] = [
            [.start(request: 1, recording: "rec_01JAGENT", mode: .meeting)],
            [.hello(version: 1, capability: SpeechServiceCapability.mint(using: &other).wireText), .start(request: 1, recording: "rec_01JAGENT", mode: .prompt)],
            [.attach(version: 1), .resume(request: 1)],
        ]
        for attempt in attempts {
            let (peer, end) = try StubPeer.pair()
            service.adopt(descriptor: end)
            for request in attempt { peer.send(request) }
            service.step(timeoutMs: 0)
            XCTAssertEqual(peer.replies(), [], "\(attempt)")
            XCTAssertTrue(peer.closed)
        }
        XCTAssertEqual(recorder.calls, [])

        clock.advance(SpeechServiceCapability.presentationMs)
        XCTAssertEqual(service.step(timeoutMs: 0), .noApp)
        XCTAssertEqual(recorder.starts, 0)

        // 6. The app's own `hello`, replayed by another peer after the app used it.
        let replayFolder = try TemporaryFolder(self)
        let (replayRead, replayWrite) = try pipeEnds()
        _ = capability.bytes.withUnsafeBytes { Glue.write(replayWrite, $0.baseAddress!, $0.count) }
        _ = closeDescriptor(replayWrite)
        let replayService = try SpeechServiceBoot.start(.onForTesting, configuration: SpeechServiceConfiguration(paths: SpeechServicePaths(stateFolder: replayFolder.sub("s"))),
                                                        descriptor: replayRead, verifier: StubVerifier(), recorder: recorder, clock: clock)
        let (app, appEnd) = try StubPeer.pair()
        replayService.adopt(descriptor: appEnd)
        app.send(.hello(version: 1, capability: capability.wireText))
        replayService.step(timeoutMs: 0)
        XCTAssertEqual(app.replies().count, 1)
        let (replay, replayEnd) = try StubPeer.pair()
        replayService.adopt(descriptor: replayEnd)
        replay.send(.hello(version: 1, capability: capability.wireText))
        replay.send(.start(request: 1, recording: "rec_01JAGENT", mode: .meeting))
        replayService.step(timeoutMs: 0)
        XCTAssertEqual(replay.replies(), [])
        XCTAssertTrue(replay.closed)
        XCTAssertEqual(recorder.starts, 0)

        // 7. The service serves one socket. The terminal's socket comes with terminal voice
        //    through the app, and passes requests to the app; it starts nothing itself.
        XCTAssertEqual(replayService.socketNames, [SpeechServicePaths.socketName])

        // 8. In the shipped build, nothing runs at all.
        XCTAssertThrowsError(try SpeechServiceBoot.start(.off, configuration: configuration, descriptor: readEnd, verifier: StubVerifier(),
                                                         recorder: recorder, clock: clock)) {
            XCTAssertEqual($0 as? SpeechServiceStartFailure, .service(.switchedOff))
        }
    }

    /// The retired terminal entry prints one line and starts nothing. Today's entry still
    /// records for the terminal; the source check below pins where it is.
    func testTheRetiredTerminalEntrySaysToUpdate() {
        XCTAssertEqual(SpeechWire.decodeReply(RetiredDictationEntry.line.dropLast()), .unknown(kind: "error"))
        XCTAssertTrue(String(decoding: RetiredDictationEntry.line, as: UTF8.self).contains(RetiredDictationEntry.message))
    }

    // MARK: The rest of the repository

    /// Each way to open the microphone or to ask for a recording, and the files it is in. A
    /// file missing from a list, or a new file, fails: list it here with the person's action
    /// that guards it.
    static let pinnedUses: [String: Set<String>] = [
        // Today's engine, and the three places that start it: the person's dictation key or
        // button in the Mac app, the person's hold in the phone app, and `--dictate-prompt`,
        // which the speech service retires.
        "startMicrophoneCapture": ["Sources/VaporML/RealtimeDictationEngine.swift", "Sources/VaporApp/SpeechCapture.swift",
                                   "Sources/VaporIOS/IOSTasksView.swift", "Sources/VaporML/TerminalDictation.swift"],
        // The microphone taps: today's engine and chunked capture's Mac source (switched off).
        "installTap": ["Sources/VaporML/RealtimeDictationEngine.swift", "Sources/VaporML/ChunkedCaptureMac.swift"],
        // `--dictate-prompt`: its runner and the one launch check that reaches it.
        "TerminalDictation": ["Sources/VaporML/TerminalDictation.swift", "Sources/VaporApp/AppDelegate.swift"],
        // The phone's record permission, asked at the person's first hold.
        "requestRecordPermission": ["Sources/VaporIOS/IOSTasksView.swift"],
        // Other ways to record or to be asked to: none exist.
        "AVAudioRecorder": [], "AVCaptureSession": [], "AudioHardwareCreateProcessTap": [], "AudioQueueNewInput": [],
        "AppIntent": [], "AudioRecordingIntent": [], "AppShortcutsProvider": [], "INIntent": [], "NSScriptCommand": [],
        "servicesProvider": [], "NSUserActivity": [],
    ]

    /// The launch flags of the app, all of them.
    static let pinnedFlags: Set<String> = ["--launch-check", "--dictate-prompt", "--render-marketing", "--render-snapshots"]

    func testTheSourcesHoldNoOtherWayToRecord() throws {
        let sources = try Self.sources()
        XCTAssertGreaterThan(sources.count, 50, "the sources were found")
        let words = try Self.wordSets()
        for (word, expected) in Self.pinnedUses {
            let found = Set(words.filter { $0.value.contains(word) }.keys)
            XCTAssertEqual(found, expected, word)
        }
        // Only the service starts chunked capture: its rules ask its recorder, on the app's
        // request, and the recorder starts the capture.
        let starters = Set(sources.filter { path, code in
            words[path]?.contains("start") == true && Self.containsText(code, "start(id:") && Self.containsText(Array(String(decoding: code, as: UTF8.self).replacingOccurrences(of: "func start(id:", with: "").utf8), "start(id:")
        }.keys)
        XCTAssertEqual(starters, ["Sources/VaporMacCore/Speech/Capture/Service/CaptureRecorder.swift",
                                  "Sources/VaporMacCore/Speech/Capture/Service/SpeechServiceCore.swift"])
        // The app's launch flags.
        let delegate = try XCTUnwrap(sources["Sources/VaporApp/AppDelegate.swift"])
        let flags = Set(Self.stringLiterals(delegate).filter { $0.hasPrefix("--") })
        XCTAssertEqual(flags, Self.pinnedFlags)
        // The service flag is named only by the launch plan.
        let serviceFlag = Set(sources.filter { path, code in
            words[path]?.contains("speech") == true && Self.stringLiterals(code).contains(SpeechServiceLaunchPlan.serviceFlag)
        }.keys)
        XCTAssertEqual(serviceFlag, ["Sources/VaporMacCore/Speech/Capture/Service/SpeechServiceCapability.swift"])
    }

    /// The check catches a planted way in.
    func testAPlantedWayInIsCaught() throws {
        var sources = try Self.sources()
        sources["Sources/VaporApp/Planted.swift"] = Array("struct StartRecording: AppIntent {}\n".utf8)
        let found = Set(sources.filter { Self.words($0.value).contains("AppIntent") }.keys)
        XCTAssertNotEqual(found, Self.pinnedUses["AppIntent"])
        XCTAssertFalse(Self.words(Self.withoutComments(Array("// AppIntent in a comment\n/* AppIntent */ AppIntents".utf8))).contains("AppIntent"))
    }

    // MARK: Reading the sources

    /// The code of every Swift file in `Sources` and `ios`, comments removed, by path. Read once.
    static func sources() throws -> [String: [UInt8]] {
        if let cached { return cached }
        let repository = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        var out: [String: [UInt8]] = [:]
        for folder in ["Sources", "ios"] {
            guard let walker = FileManager.default.enumerator(at: repository.appendingPathComponent(folder), includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in walker where url.pathExtension == "swift" {
                let path = url.resolvingSymlinksInPath().path
                let relative = String(path.dropFirst(repository.resolvingSymlinksInPath().path.count + 1))
                out[relative] = withoutComments(Array(try Data(contentsOf: url)))
            }
        }
        cached = out
        return out
    }

    nonisolated(unsafe) private static var cached: [String: [UInt8]]?
    nonisolated(unsafe) private static var cachedWords: [String: Set<String>]?

    /// Each file's words (runs of letters, digits, and `_`), read once.
    static func wordSets() throws -> [String: Set<String>] {
        if let cachedWords { return cachedWords }
        let out = try sources().mapValues(words)
        cachedWords = out
        return out
    }

    static func words(_ code: [UInt8]) -> Set<String> {
        var out: Set<String> = []
        var start: Int?
        for index in 0...code.count {
            if index < code.count, isWordByte(code[index]) {
                if start == nil { start = index }
            } else if let first = start {
                out.insert(String(decoding: code[first..<index], as: UTF8.self))
                start = nil
            }
        }
        return out
    }

    static func withoutComments(_ text: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(text.count)
        var index = 0
        var depth = 0
        let slash = UInt8(ascii: "/"), star = UInt8(ascii: "*"), newline = UInt8(ascii: "\n")
        while index < text.count {
            let next = index + 1 < text.count ? text[index + 1] : 0
            if depth == 0, text[index] == slash, next == slash {
                while index < text.count, text[index] != newline { index += 1 }
            } else if text[index] == slash, next == star {
                depth += 1
                index += 2
            } else if depth > 0, text[index] == star, next == slash {
                depth -= 1
                index += 2
            } else {
                if depth == 0 { out.append(text[index]) }
                index += 1
            }
        }
        return out
    }

    private static func isWordByte(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 95 || byte >= 0x80
    }

    static func containsText(_ code: [UInt8], _ text: String) -> Bool {
        let text = Array(text.utf8)
        guard code.count >= text.count else { return false }
        for start in 0...(code.count - text.count) where code[start] == text[0] && code[start..<(start + text.count)].elementsEqual(text) {
            return true
        }
        return false
    }

    static func stringLiterals(_ code: [UInt8]) -> [String] {
        var out: [String] = []
        var current: [UInt8]?
        var escaped = false
        for byte in code {
            if escaped {
                escaped = false
                current?.append(byte)
            } else if byte == UInt8(ascii: "\\"), current != nil {
                escaped = true
            } else if byte == UInt8(ascii: "\"") {
                if let text = current { out.append(String(decoding: text, as: UTF8.self)); current = nil } else { current = [] }
            } else if current != nil {
                current!.append(byte)
            }
        }
        return out
    }
}
