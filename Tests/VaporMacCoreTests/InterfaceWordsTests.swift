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
        XCTAssertEqual(Self.quotedLines(in: ""), "")
        XCTAssertEqual(Self.quotedLines(in: plain), "\n\n")
        XCTAssertEqual(Self.quotedLines(in: file), "\n\n" + copy + "\r\n\n" + tail)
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

    // A single-line literal must have a quote before the word. In a
    // multiline literal the opening quote may be on an earlier line.
    // In either case, removing an interpolation can join parts of a word.
    static let quoted = try! NSRegularExpression(
        pattern: #"\"[^\"\r\n]*(?:account|task|seat|\\)"#, options: [.caseInsensitive])
    static let multiline = try! NSRegularExpression(
        pattern: #"\"\"\"|account|task|seat|\\"#, options: [.caseInsensitive])

    static func scanSources() async throws -> (Int, [String]) {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let prefixLength = root.standardizedFileURL.path.count + 1
        let sources = root.appendingPathComponent("Sources")
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" } ?? []
        // Each file has its own multiline state. Read whole files in four batches
        // and report failures in a stable order on the test’s task.
        let workers = 4
        var scanned = 0
        var found: [String] = []
        try await withThrowingTaskGroup(of: (Int, [String]).self) { group in
            for first in 0..<workers {
                let batch = stride(from: first, to: files.count, by: workers).map { files[$0] }
                group.addTask { try Self.scan(batch, prefixLength: prefixLength) }
            }
            for try await (count, lines) in group {
                scanned += count
                found += lines
            }
        }
        found.sort()
        return (scanned, found)
    }

    private static func scan(_ files: [URL], prefixLength: Int) throws -> (Int, [String]) {
        var scanned = 0
        var found: [String] = []
        for file in files {
            let path = String(file.standardizedFileURL.path.dropFirst(prefixLength))
            if Self.excludedPaths.contains(where: { path.hasPrefix($0) }) { continue }
            scanned += 1
            let source = try String(contentsOf: file, encoding: .utf8)
            for (line, text) in Self.retiredUses(in: source) {
                found.append("\(path):\(line): \(text)")
            }
        }
        return (scanned, found)
    }

    static func usesRetiredWord(_ text: String) -> Bool {
        if kept.contains(text) { return false }
        var rest = text
        for phrase in keptPhrases { rest = rest.replacingOccurrences(of: phrase, with: "") }
        return retiredPattern.firstMatch(in: rest, range: NSRange(rest.startIndex..., in: rest)) != nil
    }

    private static func tripleQuote(_ first: UnsafeRawPointer, _ end: UnsafeRawPointer) -> Bool {
        let quote = UInt8(ascii: "\"")
        var current = first
        while end - current >= 3 {
            if current.load(fromByteOffset: 1, as: UInt8.self) == quote,
               current.load(fromByteOffset: 2, as: UInt8.self) == quote { return true }
            guard let next = memchr(current + 1, Int32(quote), end - current - 1) else { return false }
            current = UnsafeRawPointer(next)
        }
        return false
    }

    // Without a multiline literal, only lines with a quote can match.
    // Keep every LF so diagnostics still refer to the original source.
    private static func quotedLines(in source: String, matchingOnly: Bool = false) -> String {
        var copy = source
        return copy.withUTF8 { buffer in
            let bytes = UnsafeRawBufferPointer(buffer)
            guard var start = bytes.baseAddress else { return source }
            let end = start + bytes.count
            let newline = UInt8(ascii: "\n")
            let quote = UInt8(ascii: "\"")
            var lines: [UInt8] = []
            while start < end {
                let next = UnsafeRawPointer(memchr(start, Int32(newline), end - start)) ?? end
                if let first = UnsafeRawPointer(memchr(start, Int32(quote), next - start)) {
                    func contains(_ byte: UInt8) -> Bool {
                        // Check both cases of a lowercase ASCII letter.
                        memchr(first, Int32(byte), next - first) != nil
                            || memchr(first, Int32(byte - (UInt8(ascii: "a") - UInt8(ascii: "A"))), next - first) != nil
                    }
                    // All retired spellings require A, T and one of S or C.
                    // Removing escapes or interpolations can only drop letters.
                    // Keep triple quotes even when the word is on a later line.
                    if !matchingOnly || (contains(UInt8(ascii: "a")) && contains(UInt8(ascii: "t"))
                        && (contains(UInt8(ascii: "s")) || contains(UInt8(ascii: "c"))))
                        || tripleQuote(first, next) {
                        lines.append(contentsOf: UnsafeRawBufferPointer(start: start, count: next - start))
                    }
                }
                guard next < end else { break }
                lines.append(newline)
                start = next + 1
            }
            return String(decoding: lines, as: UTF8.self)
        }
    }

    /// The readable text in a source file that uses a retired word, with its line number.
    /// It gives what `readableText` filtered by `usesRetiredWord` gives, and reads closely
    /// only candidate lines, so a scan of every source file stays cheap.
    static func retiredUses(in original: String) -> [(Int, String)] {
        // A triple quote always survives. In that case keep every line in the file.
        let lines = quotedLines(in: original, matchingOnly: true)
        let hasBlock = NSString(string: lines).range(of: "\"\"\"", options: .literal).location != NSNotFound
        let source = hasBlock ? original : lines
        let whole = NSString(string: source)
        var results: [(Int, String)] = []
        var inBlock = false
        var next = 0
        let candidates = hasBlock ? multiline : quoted
        for match in candidates.matches(in: source, range: NSRange(location: 0, length: whole.length)) {
            // Several matches on one line read that line once.
            guard match.range.location >= next else { continue }
            let range = whole.lineRange(for: match.range)
            next = range.location + range.length
            // A line of declarations can mention many session identifiers.
            // Outside a multiline literal only a double quote can start copy.
            if hasBlock && !inBlock && whole.range(of: "\"", options: .literal, range: range).location == NSNotFound { continue }
            let line = whole.substring(with: range).trimmingCharacters(in: .newlines)
            for text in read(line: line, inBlock: &inBlock) where usesRetiredWord(text) {
                // Count LF bytes even when Foundation treats CRLF as one character.
                let number = 1 + whole.substring(to: range.location).utf8.count { $0 == UInt8(ascii: "\n") }
                results.append((number, text))
            }
        }
        return results
    }

    /// Each piece of string-literal text in a source file with its line number, outside
    /// interpolations, keeping only what a person could read: text with a space, or text
    /// that starts with a capital. Identifiers such as `vapor.accounts.inlineAdd` are left
    /// out. Each line of a multi-line literal counts as one piece.
    static func readableText(in source: String) -> [(Int, String)] {
        var results: [(Int, String)] = []
        var inBlock = false
        let normalized = source.replacingOccurrences(of: "\r\n", with: "\n")
        for (index, line) in normalized.components(separatedBy: "\n").enumerated() {
            for text in read(line: line, inBlock: &inBlock) { results.append((index + 1, text)) }
        }
        return results
    }

    /// The readable text on one source line. `inBlock` says whether the line sits inside a
    /// multi-line literal, and is updated when the line opens or closes one.
    static func read(line: String, inBlock: inout Bool) -> [String] {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if inBlock {
            if trimmed.hasPrefix("\"\"\"") { inBlock = false; return [] }
            let text = stripInterpolations(trimmed)
            return isReadable(text) ? [text] : []
        }
        if trimmed.hasPrefix("//") { return [] }
        if let open = line.range(of: "\"\"\"") {
            if line[open.upperBound...].range(of: "\"\"\"") == nil { inBlock = true }
            return literals(in: String(line[..<open.lowerBound]))
        }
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
        var chars = Array(line)[...]
        while let c = chars.popFirst() {
            if !inString {
                if c == "/" && chars.first == "/" { break }
                if c == "#" {
                    var count = 1
                    while chars.first == "#" { chars.removeFirst(); count += 1 }
                    if chars.first == "\"" { chars.removeFirst(); inString = true; hashes = count; current = "" }
                    continue
                }
                if c == "\"" { inString = true; hashes = 0; current = "" }
                continue
            }
            if hashes > 0 {
                if c == "\"" && chars.prefix(hashes).allSatisfy({ $0 == "#" }) && chars.count >= hashes {
                    chars.removeFirst(hashes)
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
                if chars.first == "(" { chars.removeFirst(); depth = 1 } else if let next = chars.popFirst() { current.append(next) }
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
