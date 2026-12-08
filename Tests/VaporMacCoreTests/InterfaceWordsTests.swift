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
        // A Vapor Forum task, which keeps its name.
        "Agents post architectural decisions, task claims, and owner questions here via `vf ask` and `vf decide`.",
        // Reason strings the daemon sends and the app matches.
        "Local seat identity unavailable",
        "Duplicate provider seat",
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

    func testInterfaceTextSaysHarnessAndSession() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sources = root.appendingPathComponent("Sources")
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" } ?? []
        var scanned = 0
        var found: [String] = []
        for file in files {
            let path = String(file.standardizedFileURL.path.dropFirst(root.standardizedFileURL.path.count + 1))
            if Self.excludedPaths.contains(where: { path.hasPrefix($0) }) { continue }
            scanned += 1
            let source = try String(contentsOf: file, encoding: .utf8)
            for (line, text) in Self.readableText(in: source) where Self.usesRetiredWord(text) {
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
        XCTAssertTrue(Self.usesRetiredWord("No active tasks"))
        XCTAssertTrue(Self.usesRetiredWord("Verify this seat"))
        XCTAssertFalse(Self.usesRetiredWord("Revoke this device in your vapor.town account."))
        XCTAssertFalse(Self.usesRetiredWord("Duplicate provider seat"))
        XCTAssertFalse(Self.usesRetiredWord("No active sessions"))
    }

    static func usesRetiredWord(_ text: String) -> Bool {
        if kept.contains(text) { return false }
        var rest = text
        for phrase in keptPhrases { rest = rest.replacingOccurrences(of: phrase, with: "") }
        return rest.range(of: retired, options: .regularExpression) != nil
    }

    /// Each piece of string-literal text in a source file with its line number, outside
    /// interpolations, keeping only what a person could read: text with a space, or text
    /// that starts with a capital. Identifiers such as `vapor.accounts.inlineAdd` are left
    /// out. Each line of a multi-line literal counts as one piece.
    static func readableText(in source: String) -> [(Int, String)] {
        var results: [(Int, String)] = []
        var inBlock = false
        for (index, line) in source.components(separatedBy: "\n").enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if inBlock {
                if trimmed.hasPrefix("\"\"\"") { inBlock = false; continue }
                let text = stripInterpolations(trimmed)
                if isReadable(text) { results.append((index + 1, text)) }
                continue
            }
            if trimmed.hasPrefix("//") { continue }
            if let open = line.range(of: "\"\"\"") {
                if line[open.upperBound...].range(of: "\"\"\"") == nil { inBlock = true }
                for text in literals(in: String(line[..<open.lowerBound])) { results.append((index + 1, text)) }
                continue
            }
            for text in literals(in: line) { results.append((index + 1, text)) }
        }
        return results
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
