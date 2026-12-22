// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

#if VAPOR_INTERFACE_PREFLIGHT
@main
enum InterfaceWordsTests {
    static func main() async throws {
        let (scanned, found) = try await scanSources()
        guard scanned > 50 else {
            print("Expected to read the app's sources.")
            exit(1)
        }
        guard found.isEmpty else {
            for line in found { print(line) }
            print("Interface text uses a retired word for a harness or a session.")
            exit(1)
        }
    }
}
#else
import XCTest
@testable import VaporMacCore

/// The glossary names a harness and a session. These tests keep the retired words for
/// those two concepts out of the text a person reads anywhere in the apps: every string
/// literal under `Sources/`, outside generated bindings.
/// spec[verify naming.session.sense] spec[ref naming.harness.sense]
final class InterfaceWordsTests: XCTestCase {
    func testInterfaceTextSaysHarnessAndSession() async throws {
        let (scanned, found) = try await Self.scanSources()
        XCTAssertGreaterThan(scanned, 50, "The scan must read the app's sources.")
        XCTAssertEqual(found, [], "Interface text uses a retired word for a harness or a session.")
    }

    func testScanReportsNestedSourcePathsAndExcludesGeneratedBindings() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("Notes 50%/Café")
        let generated = root.appendingPathComponent("VaporCoreBindings")
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        try manager.createDirectory(at: generated, withIntermediateDirectories: true)
        let copy = "\nText(\"Choose a Seat\")"
        for url in [folder.appendingPathComponent("Notes.swift"), folder.appendingPathComponent("Notes.txt"),
                    generated.appendingPathComponent("Generated.swift")] {
            try copy.write(to: url, atomically: false, encoding: .utf8)
        }
        let (count, found) = try await Self.scanSources(in: root.path)
        XCTAssertEqual(count, 1)
        XCTAssertEqual(found, ["Sources/Notes 50%/Café/Notes.swift:2: Choose a Seat"])
    }

    func testSummaryAndFactsSayHarness() {
        XCTAssertEqual(AccountsSummary.line(accounts: []), "No harnesses yet")
        let task = TaskRecord(id: "task-1", prompt: "p", title: "t", provider: .claude, cwd: "/w", project: "w",
                              rexSession: "", state: .working, headline: "", createdAtSecs: 1, updatedAtSecs: 1)
        let labels = SessionFacts.facts(task: task, accountLabel: "work", modelLabel: nil, hostName: nil,
                                        homeDirectory: "/home/dev", nowSecs: 2).map(\.label)
        XCTAssertTrue(labels.contains("Harness"))
        XCTAssertFalse(labels.contains { Self.usesRetiredWord($0) })
    }

    func testScannerFindsRetiredWordsAndSkipsIdentifiers() {
        func texts(_ source: String) -> [String] { Self.readableText(in: source).map(\.1) }
        XCTAssertEqual(texts(#"Text("Add account")"#), ["Add account"])
        XCTAssertEqual(texts(#".accessibilityIdentifier("vapor.accounts.inlineAdd")"#), [])
        XCTAssertEqual(texts(#"Text("\(task.title) is done")"#), [" is done"])
        XCTAssertEqual(texts(#"// Text("Add account")"#), [])
        XCTAssertEqual(texts(##"let q = #"{"q":"Which account?"}"#"##), [#"{"q":"Which account?"}"#])
        XCTAssertEqual(texts("let s = \"\"\"\n    Sync your accounts\n    \\(task.id)\n    \"\"\"\nText(\"Done\")"),
                       ["Sync your accounts", "Done"])
        // The cheap scan agrees with the full one, line numbers included.
        let sample = """
            Text("Done")
            Text("Add account") // Text("Old task")
            // Text("No seats")
            let help = \"\"\"
                Sync your Tasks
                \\(task.id) is fine
                \"\"\"
            .accessibilityIdentifier("vapor.accounts.inlineAdd")
            Button("Dismiss Task") {}; Text("Verify this SEAT")
            """
        let full = Self.readableText(in: sample).filter { Self.usesRetiredWord($0.1) }
        XCTAssertEqual(full.map(\.1), ["Add account", "Sync your Tasks", "Dismiss Task", "Verify this SEAT"])
        XCTAssertEqual(full.map(\.0), [2, 5, 9, 9])
        XCTAssertEqual(Self.retiredUses(in: sample).map(\.1), full.map(\.1))
        XCTAssertEqual(Self.retiredUses(in: sample).map(\.0), full.map(\.0))
        XCTAssertTrue(Self.usesRetiredWord("No active tasks"))
        XCTAssertTrue(Self.usesRetiredWord("Verify this seat"))
        XCTAssertFalse(Self.usesRetiredWord("Revoke this device in your vapor.town account."))
        XCTAssertFalse(Self.usesRetiredWord("Duplicate provider seat"))
        XCTAssertFalse(Self.usesRetiredWord("No active sessions"))
    }

    func testSkippingDeclarationsKeepsUnquotedLinesInsideMultilineCopy() {
        let sample = #"""
            let task = TaskRecord()
            let account = source.task
            Text("Dismiss Task")
            let help = """
                Read the Account
                No SEATS available
                \(task.id)
                """
            Task { view.task = await read(account) }
            Text(#"Select an account"#)
            """#
        let full = Self.readableText(in: sample).filter { Self.usesRetiredWord($0.1) }
        XCTAssertEqual(full.map(\.1), ["Dismiss Task", "Read the Account", "No SEATS available", "Select an account"])
        XCTAssertEqual(Self.retiredUses(in: sample).map(\.0), full.map(\.0))
        XCTAssertEqual(Self.retiredUses(in: sample).map(\.1), full.map(\.1))
    }

    func testQuotedCandidatesMatchTheFullScanWithInterpolationAndMultipleLiterals() {
        let inline = #"""
            let task = "Ready"; Text("Verify Seat")
            Image(systemName: "pencil"); Button("Add ac\(suffix)count") {}
            Text("Dismiss Ta\(id)sk"); Text("Read your seats")
            Text("Mission updated")
            // Text("Add seat")
            """#
        let block = #"""
            let message = """
                Verify Se\(id)at
                Dismiss all tasks
                """
            """#
        for (sample, expected) in [(inline, ["Verify Seat", "Add account", "Dismiss Task", "Read your seats"]),
                                   (block, ["Verify Seat", "Dismiss all tasks"])] {
            let full = Self.readableText(in: sample).filter { Self.usesRetiredWord($0.1) }
            let fast = Self.retiredUses(in: sample)
            XCTAssertEqual(full.map(\.1), expected)
            XCTAssertEqual(fast.map(\.0), full.map(\.0))
            XCTAssertEqual(fast.map(\.1), full.map(\.1))
        }
    }

    func testQuotedCandidatesKeepUnicodeAndLineNumbers() {
        let sample = #"""
            // 🎙️ Text("Assign task")
            Text("👩‍💻 Find an Account"); Text("Café seats")
            Text(#"選択 TASKS"#)
            Text("Nave\#u{301} Ta\(id)sk")
            let help = """
                ☕ Opening SEAT
                """
            Text("Done")
            """#
        let full = Self.readableText(in: sample).filter { Self.usesRetiredWord($0.1) }
        let fast = Self.retiredUses(in: sample)
        XCTAssertEqual(full.map(\.0), [2, 2, 3, 4, 6])
        XCTAssertEqual(full.map(\.1), ["👩‍💻 Find an Account", "Café seats", "選択 TASKS", "Nave\u{301} Task", "☕ Opening SEAT"])
        XCTAssertEqual(fast.map(\.0), full.map(\.0))
        XCTAssertEqual(fast.map(\.1), full.map(\.1))
    }

    func testQuotedLinesPreserveCopyAndDiagnosticLocations() {
        let plain = "let task = 1\n\n"
        let copy = #"Text("Reopen 👩‍💻 Ta\(id)sk")"#
        let tail = #"Button("Pick a Seat") {}"#
        let file = plain + copy + "\r\nlet account = 2\n" + tail
        XCTAssertTrue(Self.candidates(in: "").isEmpty)
        XCTAssertTrue(Self.candidates(in: plain).isEmpty)
        let candidates = Self.candidates(in: file.replacingOccurrences(of: "\r\n", with: "\n"))
        XCTAssertEqual(candidates.map(\.0), [3, 5])
        XCTAssertEqual(candidates.map(\.1), [copy, tail])
        let found = Self.retiredUses(in: file)
        XCTAssertEqual(found.map(\.0), [3, 5])
        XCTAssertEqual(found.map(\.1), ["Reopen 👩‍💻 Task", "Pick a Seat"])
        let windows = plain.replacingOccurrences(of: "\n", with: "\r\n") + copy + "\r\nlet account = 2\r\n" + tail
        XCTAssertEqual(Self.retiredUses(in: windows).map(\.0), [3, 5])
        XCTAssertEqual(Self.readableText(in: windows).map(\.0), [3, 5])

        // Both delimiters survive the filter. Keep the unquoted line between them.
        let block = plain + "let title = \"\"\"\nRead the account\n\"\"\""
        XCTAssertEqual(Self.retiredUses(in: block).map(\.0), [4])
        XCTAssertEqual(Self.retiredUses(in: block).map(\.1), ["Read the account"])
        // A comment with three quotes cannot open a new literal.
        let closed = block + "\nlet task = 4\n// \"\"\"\naccount.seats = 2\n" + tail
        XCTAssertEqual(Self.candidates(in: closed).map(\.0), [3, 4, 5, 7, 9])
        XCTAssertEqual(Self.retiredUses(in: closed).map(\.0), [4, 9])
        XCTAssertEqual(Self.retiredUses(in: closed).map(\.1), ["Read the account", "Pick a Seat"])
    }

    func testFilterKeepsEveryRetiredSpellingSplitAnywhereInAnInterpolation() {
        let words = ["account", "Account", "ACCOUNTS", "task", "Tasks", "TASK", "seats", "Seat", "SEATS"]
        let examples = words.flatMap { word in
            (1..<word.count).map { index in
                "Text(\"Choose \(word.prefix(index))\\(id)\(word.dropFirst(index))\")"
            }
        }
        let source = (["Text(\"Welcome\")", "let t = \"\"\"", "Read the account", "\"\"\""] + examples)
            .joined(separator: "\n")
        for input in [source, examples.joined(separator: "\r\n")] {
            let full = Self.readableText(in: input).filter { Self.usesRetiredWord($0.1) }
            let fast = Self.retiredUses(in: input)
            XCTAssertGreaterThanOrEqual(full.count, examples.count)
            XCTAssertEqual(fast.map(\.0), full.map(\.0))
            XCTAssertEqual(fast.map(\.1), full.map(\.1))
        }
        // The final quote can close a later literal. Interpolation can
        // split the same word more than once, even inside a block.
        let joined = #"""
            Button("Save") { show("Close Ta\(a)s\(b)k") }.task(update)
            let help = """
                Verify S\(x)E\(y)A\(z)T
                """
            Text("Read a\(x)cc\(y)ount") // trailing task
            Text("Done").task(update)
            """#
        let matches = Self.retiredUses(in: joined)
        XCTAssertEqual(matches.map(\.0), [1, 3, 5])
        XCTAssertEqual(matches.map(\.1), ["Close Task", "Verify SEAT", "Read account"])
    }

    func testCandidatesIncludeEverySpellingAndKeepMultilineBoundaries() {
        let words = ["account", "task", "seat"].flatMap { root in
            [root, root.capitalized, root.uppercased(), root + "s", root.capitalized + "s", root.uppercased() + "S"]
        }
        let declarations = ["// \"\"\"", "let value = \"\"\"", "No matching words", "Close this Task", "\"\"\""]
        let lines = words.map { "Text(\"Review \($0)\")" } + declarations + [
            #"Text("Verify se\(model.id)at")"#,
            #"Text("Restore tavapor.town accountsk")"#,
            #"Text("Open a Task")"#,
            #"Text("Skip this mask")"#,
            #"Text("Choose an ACCOUNT")"#
        ]
        let source = lines.joined(separator: "\r\n")
        let accents = "\"\"\"\r\nReview this Task\r\n\u{0301}A Seat\r\n\"\"\""
        let repeated = "\"\"\"\nExamples\r\r\nOpen a Task\r\nChoose a Seat\n\"\"\""
        for input in [lines.joined(separator: "\n"), source, accents, accents.replacingOccurrences(of: "\r", with: ""), repeated] {
            let full = Self.readableText(in: input).filter { Self.usesRetiredWord($0.1) }
            let fast = Self.retiredUses(in: input)
            if input == source { XCTAssertEqual(full.count, words.count + 5) }
            XCTAssertFalse(full.isEmpty)
            XCTAssertEqual(fast.map(\.0), full.map(\.0))
            XCTAssertEqual(fast.map(\.1), full.map(\.1))
        }
    }
}
#endif

// Run the same pass in the fast preflight and in both platform test suites.
private extension InterfaceWordsTests {
    /// Generated code is renamed where it is generated.
    static let excludedPaths = [
        "Sources/VaporCoreBindings/",
    ]

    /// Exact strings that keep a retired word in a sense the glossary keeps.
    static let kept: Set<String> = [
        // Reason strings the daemon sends and the app matches.
        "Local seat identity unavailable",
        "Duplicate provider seat",
        // The native SDK reports the end of a connection task.
        "connection task stopped",
        // A flight recorder detail, which names the wire field.
        "account= status=",
    ]

    /// Phrases inside a string that name something else: the vapor.town account, and the
    /// separate program that assigns provider logins to Macs.
    static let keptPhrases = [
        "vapor.town account",
        "Vapor Account",
        "account manager",
    ]

    static let retired = #"\b([Aa]ccounts?|ACCOUNTS?|[Tt]asks?|TASKS?|[Ss]eats?|SEATS?)\b"#
    // Compiled once: the scan checks many strings.
    static let retiredPattern = try! NSRegularExpression(pattern: retired)

    static func scanSources() async throws -> (Int, [String]) {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try await scanSources(in: root.appendingPathComponent("Sources").path)
    }

    static func scanSources(in sources: String) async throws -> (Int, [String]) {
        // Enumerate relative names directly. Resolving a second URL and normalizing
        // the same absolute directory for every file adds work to both test suites.
        let files = FileManager.default.enumerator(atPath: sources)?
            .compactMap { $0 as? String }
            .filter { ($0 as NSString).pathExtension == "swift" } ?? []
        // Each file has its own multiline state. Read whole files in four batches
        // and report failures in a stable order on the test’s task.
        let workers = 4
        var scanned = 0
        var found: [String] = []
        try await withThrowingTaskGroup(of: (Int, [String]).self) { group in
            for first in 0..<workers {
                let batch = stride(from: first, to: files.count, by: workers).map { files[$0] }
                group.addTask { try Self.scan(batch, sources: sources) }
            }
            for try await (count, lines) in group {
                scanned += count
                found += lines
            }
        }
        found.sort()
        return (scanned, found)
    }

    private static func scan(_ files: [String], sources: String) throws -> (Int, [String]) {
        var scanned = 0
        var found: [String] = []
        for file in files {
            let path = "Sources/" + file
            if Self.excludedPaths.contains(where: { path.hasPrefix($0) }) { continue }
            scanned += 1
            let source = try String(contentsOfFile: sources + "/" + file, encoding: .utf8)
            for (line, text) in Self.retiredUses(in: source) {
                found.append("\(path):\(line): \(text)")
            }
        }
        return (scanned, found)
    }

    static func usesRetiredWord(_ text: String) -> Bool {
        if kept.contains(text) { return false }
        var rest = text
        for phrase in keptPhrases where rest.contains(phrase) {
            rest = rest.replacingOccurrences(of: phrase, with: "")
        }
        return retiredPattern.firstMatch(in: rest, range: NSRange(rest.startIndex..., in: rest)) != nil
    }

    // Preserve the original line numbers without allocating strings for skipped lines.
    // The same parser tracks delimiters here so we can skip declarations again after a block closes.
    private static func candidates(in source: String) -> [(Int, String)] {
        // CR normalization and combining marks after a line break can change
        // Foundation's line boundaries. Share its exact split for these files.
        func allLines() -> [(Int, String)] {
            sourceLines(in: source).enumerated().map { ($0.offset + 1, $0.element) }
        }
        var copy = source
        return copy.withUTF8 { buffer in
            let bytes = UnsafeRawBufferPointer(buffer)
            guard var start = bytes.baseAddress else { return [] }
            if memchr(start, Int32(UInt8(ascii: "\r")), bytes.count) != nil { return allLines() }
            let end = start + bytes.count
            let newline = Int32(UInt8(ascii: "\n"))
            let quote = Int32(UInt8(ascii: "\""))
            var number = 0
            var lines: [(Int, String)] = []
            var inBlock = false
            while start < end {
                number += 1
                if number > 1, start.load(as: UInt8.self) >= 0x80 { return allLines() }
                let next = UnsafeRawPointer(memchr(start, newline, end - start)) ?? end
                if let first = inBlock ? start : UnsafeRawPointer(memchr(start, quote, next - start)) {
                    let delimiter = contains("\"\"\"", from: first, to: next)
                    let limit = inBlock || delimiter ? next : finalQuote(start: first, end: next)
                    if delimiter || mayContainWord(from: first, to: limit) {
                        let row = UnsafeRawBufferPointer(start: start, count: next - start)
                        let line = String(decoding: row, as: UTF8.self)
                        lines.append((number, line))
                        if delimiter { _ = read(line: line, inBlock: &inBlock) }
                    }
                }
                guard next < end else { break }
                start = next + 1
            }
            return lines
        }
    }

    // Search only positions with enough bytes left for the complete spelling.
    private static func contains(_ text: StaticString, from start: UnsafeRawPointer, to end: UnsafeRawPointer) -> Bool {
        let length = text.utf8CodeUnitCount
        precondition(length > 0)
        var position = start
        while end - position >= length,
              let found = memchr(position, Int32(text.utf8Start.pointee), end - position - length + 1) {
            if memcmp(found, text.utf8Start, length) == 0 { return true }
            position = UnsafeRawPointer(found) + 1
        }
        return false
    }

    // The parser can drop escapes, interpolations and exempt phrases.
    // A match still needs its letters in source order.
    private static func hasLetters(_ text: StaticString, from start: UnsafeRawPointer, to end: UnsafeRawPointer) -> Bool {
        var index = 0
        var next = start
        while index < text.utf8CodeUnitCount {
            guard next < end,
                  let found = memchr(next, Int32(text.utf8Start[index]), end - next) else { return false }
            next = UnsafeRawPointer(found) + 1
            index += 1
        }
        return true
    }

    // Outside a multiline string, the parser only returns closed literals.
    // Stop before the last quote to skip trailing identifiers and comments.
    private static func finalQuote(start: UnsafeRawPointer, end: UnsafeRawPointer) -> UnsafeRawPointer {
        var last = start
        while last + 1 < end,
              let next = memchr(last + 1, Int32(UInt8(ascii: "\"")), end - (last + 1)) {
            last = UnsafeRawPointer(next)
        }
        return last
    }

    private static func mayContainWord(from start: UnsafeRawPointer, to end: UnsafeRawPointer) -> Bool {
        if memchr(start, Int32(UInt8(ascii: "\\")), end - start) != nil {
            return hasLetters("ask", from: start, to: end) || hasLetters("ASK", from: start, to: end)
                || hasLetters("eat", from: start, to: end) || hasLetters("EAT", from: start, to: end)
                || hasLetters("ccount", from: start, to: end) || hasLetters("CCOUNT", from: start, to: end)
        }
        // Each capitalization in the glossary pattern has one of these endings.
        // The kept phrases that we remove also contain the ending of “account”.
        return contains("ask", from: start, to: end) || contains("ASK", from: start, to: end)
            || contains("eat", from: start, to: end) || contains("EAT", from: start, to: end)
            || contains("ccount", from: start, to: end) || contains("CCOUNT", from: start, to: end)
    }

    /// Same results as filtering readableText(in:) by usesRetiredWord.
    static func retiredUses(in original: String) -> [(Int, String)] {
        var results: [(Int, String)] = []
        var inBlock = false
        for (number, line) in candidates(in: original) {
            for text in read(line: line, inBlock: &inBlock) where usesRetiredWord(text) {
                results.append((number, text))
            }
        }
        return results
    }

    private static func sourceLines(in source: String) -> [String] {
        source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    }

    /// Each piece of string-literal text in a source file with its line number, outside
    /// interpolations, keeping only what a person could read: text with a space, or text
    /// that starts with a capital. Identifiers such as `vapor.accounts.inlineAdd` are left
    /// out. Each line of a multi-line literal counts as one piece.
    static func readableText(in source: String) -> [(Int, String)] {
        var results: [(Int, String)] = []
        var inBlock = false
        for (index, line) in sourceLines(in: source).enumerated() {
            for text in read(line: line, inBlock: &inBlock) { results.append((index + 1, text)) }
        }
        return results
    }

    /// The readable text on one source line. `inBlock` says whether the line sits inside a
    /// multi-line literal, and is updated when the line opens or closes one.
    static func read(line: String, inBlock: inout Bool) -> [String] {
        if inBlock {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("\"\"\"") { inBlock = false; return [] }
            let text = stripInterpolations(trimmed)
            return isReadable(text) ? [text] : []
        }
        if let open = line.range(of: "\"\"\"") {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("//") { return [] }
            if line[open.upperBound...].range(of: "\"\"\"") == nil { inBlock = true }
            return literals(in: String(line[..<open.lowerBound]))
        }
        // The literal parser already stops at // outside a string.
        return literals(in: line)
    }

    static func isReadable(_ text: String) -> Bool {
        text.contains(" ") || text.first?.isUppercase == true
    }

    static func stripInterpolations(_ text: String) -> String {
        var out = ""
        var depth = 0
        var chars = Array(text)[...]
        while let c = chars.popFirst() {
            if depth > 0 {
                if c == "(" { depth += 1 } else if c == ")" { depth -= 1 }
                continue
            }
            if c == "\\" {
                while chars.first == "#" { chars.removeFirst() }
                if chars.first == "(" { chars.removeFirst(); depth = 1; continue }
            }
            out.append(c)
        }
        return out
    }

    static func literals(in line: String) -> [String] {
        var results: [String] = []
        var current = ""
        var inString = false
        var hashes = 0
        var depth = 0
        // Keep one cursor over the characters, including lookahead for raw
        // delimiters. Repeatedly slicing off individual characters makes
        // even a long declaration before the first quote expensive.
        let chars = Array(line)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            i += 1
            if !inString {
                if c == "/" && i < chars.count && chars[i] == "/" { break }
                if c == "#" {
                    let start = i - 1
                    while i < chars.count && chars[i] == "#" { i += 1 }
                    if i < chars.count && chars[i] == "\"" {
                        hashes = i - start
                        i += 1
                        inString = true
                        current = ""
                    }
                    continue
                }
                if c == "\"" { inString = true; hashes = 0; current = "" }
                continue
            }
            if hashes > 0 {
                if c == "\"" && chars.count - i >= hashes && chars[i..<(i + hashes)].allSatisfy({ $0 == "#" }) {
                    i += hashes
                    inString = false
                    if isReadable(current) { results.append(current) }
                } else {
                    current.append(c)
                }
                continue
            }
            if depth > 0 {
                if c == "(" { depth += 1 } else if c == ")" { depth -= 1 }
                continue
            }
            if c == "\\" {
                if i < chars.count {
                    if chars[i] == "(" { depth = 1 } else { current.append(chars[i]) }
                    i += 1
                }
                continue
            }
            if c == "\"" {
                inString = false
                if isReadable(current) { results.append(current) }
                continue
            }
            current.append(c)
        }
        return results
    }
}
