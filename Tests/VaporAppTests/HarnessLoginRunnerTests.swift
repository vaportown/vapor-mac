// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import Foundation
import VaporMacCore
import XCTest
@testable import VaporApp

@MainActor
final class HarnessLoginRunnerTests: XCTestCase {
    func testClaudeLoginCapturesBrowserURLOpensOnceAndCompletesReceipt() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let bin = root.appendingPathComponent("bin")
        let home = root.appendingPathComponent("home")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let fakeClaude = bin.appendingPathComponent("claude")
        let script = """
        #!/bin/sh
        if [ "$1" = "auth" ] && [ "$2" = "login" ]; then
          "$BROWSER" "https://claude.ai/oauth/authorize?state=test-state"
          sleep 0.2
          exit 0
        fi
        if [ "$1" = "auth" ] && [ "$2" = "status" ]; then
          exit 0
        fi
        exit 9
        """
        try Data(script.utf8).write(to: fakeClaude)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeClaude.path)

        let plan = try ProfileLoginPlan.build(provider: .claude, label: "work", homeDirectory: home.path)
        var openedURLs: [URL] = []
        var reportedURLs: [URL] = []
        let finished = expectation(description: "claude login completes")
        var finalResult: Result<Void, Error>?

        let runner = HarnessLoginRunner(configuration: .init(
            shellPath: "/bin/sh",
            shellArguments: ["-c"],
            environment: ["PATH": bin.path + ":/usr/bin:/bin"],
            openURL: { url in openedURLs.append(url) }
        ))

        runner.start(
            provider: .claude,
            plan: plan,
            onAuthURL: { url in reportedURLs.append(url) },
            onComplete: { result in
                finalResult = result
                finished.fulfill()
            }
        )

        wait(for: [finished], timeout: 10)
        if case .failure(let err) = finalResult {
            XCTFail("Expected login to succeed, got error: \(err)")
        }
        XCTAssertTrue(plan.hasCompletedLogin)
        XCTAssertEqual(openedURLs.map(\.host), ["claude.ai"])
        XCTAssertEqual(reportedURLs.map(\.host), ["claude.ai"])
    }

    func testCodexLoginCapturesStderrURLWithoutDuplicateOpen() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let bin = root.appendingPathComponent("bin")
        let home = root.appendingPathComponent("home")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let fakeCodex = bin.appendingPathComponent("codex")
        let script = """
        #!/bin/sh
        if [ "$1" = "login" ] && [ "$2" = "status" ]; then
          exit 0
        fi
        if [ "$1" = "login" ]; then
          echo "https://auth.openai.com/oauth/authorize?state=codex-secret" >&2
          sleep 0.1
          exit 0
        fi
        exit 9
        """
        try Data(script.utf8).write(to: fakeCodex)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeCodex.path)

        let plan = try ProfileLoginPlan.build(provider: .codex, label: "benzguo", homeDirectory: home.path)
        var openedURLs: [URL] = []
        var reportedURLs: [URL] = []
        let finished = expectation(description: "codex login completes")
        var finalResult: Result<Void, Error>?

        let runner = HarnessLoginRunner(configuration: .init(
            shellPath: "/bin/sh",
            shellArguments: ["-c"],
            environment: ["PATH": bin.path + ":/usr/bin:/bin"],
            openURL: { url in openedURLs.append(url) }
        ))

        runner.start(
            provider: .codex,
            plan: plan,
            onAuthURL: { url in reportedURLs.append(url) },
            onComplete: { result in
                finalResult = result
                finished.fulfill()
            }
        )

        wait(for: [finished], timeout: 10)
        if case .failure(let err) = finalResult {
            XCTFail("Expected codex login to succeed, got error: \(err)")
        }
        XCTAssertTrue(plan.hasCompletedLogin)
        XCTAssertTrue(openedURLs.isEmpty, "stderr-printed URL should not trigger a duplicate browser open")
        XCTAssertEqual(reportedURLs.map(\.host), ["auth.openai.com"])
    }

    func testFailedLoginRedactsOAuthQueryParametersFromError() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let bin = root.appendingPathComponent("bin")
        let home = root.appendingPathComponent("home")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let fakeCodex = bin.appendingPathComponent("codex")
        let script = """
        #!/bin/sh
        echo "Error: failed opening https://auth.openai.com/oauth/authorize?state=leak-me-not" >&2
        exit 1
        """
        try Data(script.utf8).write(to: fakeCodex)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeCodex.path)

        let plan = try ProfileLoginPlan.build(provider: .codex, label: "failcase", homeDirectory: home.path)
        let finished = expectation(description: "failed login reports error")
        var errorMessage: String?

        let runner = HarnessLoginRunner(configuration: .init(
            shellPath: "/bin/sh",
            shellArguments: ["-c"],
            environment: ["PATH": bin.path + ":/usr/bin:/bin"],
            openURL: { _ in }
        ))

        runner.start(
            provider: .codex,
            plan: plan,
            onAuthURL: { _ in },
            onComplete: { result in
                if case .failure(let err) = result {
                    errorMessage = err.localizedDescription
                }
                finished.fulfill()
            }
        )

        wait(for: [finished], timeout: 10)
        let msg = try XCTUnwrap(errorMessage)
        XCTAssertFalse(msg.contains("leak-me-not"))
        XCTAssertTrue(msg.contains("[sign-in link]"))
    }
}
#endif
