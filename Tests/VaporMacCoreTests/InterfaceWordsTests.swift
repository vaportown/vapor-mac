import Foundation
import XCTest
@testable import VaporMacCore

/// The glossary names a harness and a session. These tests keep the retired words for
/// those two concepts out of the text a person reads on the main surfaces of both apps.
/// spec[verify naming.harness.sense] spec[verify naming.session.sense]
final class InterfaceWordsTests: XCTestCase {
    /// Files that hold the harness list, the session list, their empty states, the menu
    /// bar panel and app menu, Settings section titles, and the iPhone equivalents.
    static let surfaces = [
        "Sources/VaporApp/AccountsSection.swift",
        "Sources/VaporApp/InlineAddAccountSection.swift",
        "Sources/VaporApp/AddAccountView.swift",
        "Sources/VaporApp/TasksView.swift",
        "Sources/VaporApp/PoolView.swift",
        "Sources/VaporApp/DispatchBar.swift",
        "Sources/VaporApp/DaemonRecoveryView.swift",
        "Sources/VaporApp/SettingsView.swift",
        "Sources/VaporApp/MainWindow/MainWindowModel.swift",
        "Sources/VaporApp/MainWindow/MainWindowView.swift",
        "Sources/VaporApp/MainWindow/MainSidebarView.swift",
        "Sources/VaporApp/MainWindow/MainSettingsView.swift",
        "Sources/VaporApp/MainWindow/MainWindowController.swift",
        "Sources/VaporApp/MainWindow/SessionDetailView.swift",
        "Sources/VaporIOS/IOSTasksView.swift",
        "Sources/VaporIOS/IOSPoolView.swift",
        "Sources/VaporIOS/IOSHostsView.swift",
        "Sources/VaporIOS/IOSSettingsView.swift",
        "Sources/VaporIOS/IOSPromptEditor.swift",
        "Sources/VaporIOS/OnboardingSignInView.swift",
        "Sources/VaporMacCore/SessionBrowser.swift",
        "Sources/VaporMacCore/AccountInventory.swift",
        "Sources/VaporMacCore/PoolReducer.swift",
        "Sources/VaporUI/VaporComponents.swift",
    ]

    /// Senses of the words the glossary keeps: the vapor.town account, and the external
    /// manager that assigns provider logins to Macs.
    static let kept = [
        "vapor.town account",
        "Vapor Account",
        "account manager",
    ]

    static let retired = #"\b([Aa]ccounts?|ACCOUNTS?|[Tt]asks?|TASKS?)\b"#

    func testMainSurfacesSayHarnessAndSession() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var found: [String] = []
        for path in Self.surfaces {
            let source = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            for (index, line) in source.components(separatedBy: "\n").enumerated() {
                for text in Self.readableLiterals(in: line) where Self.usesRetiredWord(text) {
                    found.append("\(path):\(index + 1): \(text)")
                }
            }
        }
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
        XCTAssertEqual(Self.readableLiterals(in: #"Text("Add account")"#), ["Add account"])
        XCTAssertEqual(Self.readableLiterals(in: #".accessibilityIdentifier("vapor.accounts.inlineAdd")"#), [])
        XCTAssertEqual(Self.readableLiterals(in: #"Text("\(task.title) is done")"#), [" is done"])
        XCTAssertEqual(Self.readableLiterals(in: #"// Text("Add account")"#), [])
        XCTAssertTrue(Self.usesRetiredWord("No active tasks"))
        XCTAssertFalse(Self.usesRetiredWord("Revoke this device in your vapor.town account."))
        XCTAssertFalse(Self.usesRetiredWord("No active sessions"))
    }

    static func usesRetiredWord(_ text: String) -> Bool {
        var rest = text
        for phrase in kept { rest = rest.replacingOccurrences(of: phrase, with: "") }
        return rest.range(of: retired, options: .regularExpression) != nil
    }

    /// The parts of each string literal on a line outside interpolations, keeping only
    /// those a person could read: text with a space, or text that starts with a capital.
    /// Identifiers such as `vapor.accounts.inlineAdd` are left out.
    static func readableLiterals(in line: String) -> [String] {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("//") || trimmed.hasPrefix("///") || line.contains("\"\"\"") { return [] }
        var results: [String] = []
        var current = ""
        var inString = false
        var depth = 0
        var chars = Array(line)[...]
        while let c = chars.popFirst() {
            if !inString {
                if c == "/" && chars.first == "/" { break }
                if c == "\"" { inString = true; current = "" }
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
                if current.contains(" ") || current.first?.isUppercase == true { results.append(current) }
                continue
            }
            current.append(c)
        }
        return results
    }
}
