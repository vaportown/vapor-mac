// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

/// The glossary names a harness and a session. These tests keep the retired words for
/// those two concepts out of the text a person reads anywhere in the apps: every string
/// literal under `Sources/`, outside generated bindings.
/// spec[verify naming.session.sense] spec[ref naming.harness.sense]
final class InterfaceWordsTests: XCTestCase {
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

    // Include every spelling in retiredPattern. Removing an interpolation or escape
    // can join fragments of a word. Triple quotes change which lines we read.
    private static let quote = Data("\"".utf8)
    private static let newline = Data("\n".utf8)
    private static let candidates = [
        "\"\"\"", "\\", "account", "Account", "ACCOUNT", "task", "Task", "TASK", "seat", "Seat", "SEAT",
    ].map { Data($0.utf8) }

    func testInterfaceTextSaysHarnessAndSession() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let prefixLength = root.standardizedFileURL.path.count + 1
        let sources = root.appendingPathComponent("Sources")
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" } ?? []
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

    static func usesRetiredWord(_ text: String) -> Bool {
        if kept.contains(text) { return false }
        var rest = text
        for phrase in keptPhrases { rest = rest.replacingOccurrences(of: phrase, with: "") }
        return retiredPattern.firstMatch(in: rest, range: NSRange(rest.startIndex..., in: rest)) != nil
    }

    /// The readable text in a source file that uses a retired word, with its line number.
    /// It gives what `readableText` filtered by `usesRetiredWord` gives, and reads closely
    /// only candidate lines, so a scan of every source file stays cheap.
    static func retiredUses(in source: String) -> [(Int, String)] {
        let bytes = Data(source.utf8)
        var results: [(Int, String)] = []
        var inBlock = false
        var next = 0
        while next < bytes.count {
            // Outside a multiline literal, jump to the next line with a quote.
            guard let first = inBlock ? next : bytes.range(of: quote, in: next..<bytes.count)?.lowerBound else { break }
            let end = bytes.range(of: newline, in: first..<bytes.count)?.lowerBound ?? bytes.count
            defer { next = end + 1 }
            guard inBlock || candidates.contains(where: { bytes.range(of: $0, in: first..<end) != nil }) else { continue }
            let start = bytes.range(of: newline, options: .backwards, in: next..<first)?.upperBound ?? next
            // The delimiters are UTF-8 boundaries. Handle other line breaks within this slice.
            String(decoding: bytes[start..<end], as: UTF8.self).enumerateLines { line, _ in
                for text in read(line: line, inBlock: &inBlock) where usesRetiredWord(text) {
                    let number = bytes.prefix(start).count { $0 == UInt8(ascii: "\n") } + 1
                    results.append((number, text))
                }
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
        for (index, line) in source.components(separatedBy: "\n").enumerated() {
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
