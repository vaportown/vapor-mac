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
        if [ "$1" != "-c" ] || [ "$2" != 'cli_auth_credentials_store="file"' ]; then
          echo "missing file-backed credential store flag: $*" >&2
          exit 8
        fi
        shift 2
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

        let plan = try ProfileLoginPlan.build(provider: .codex, label: "personal", homeDirectory: home.path)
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

    func testInterleavedOutputKeepsSplitLinksAndUTF8OnTheirOwnPipes() {
        let buffer = LoginOutputBuffer()
        let link = "https://example.invalid/sign-in?state="
        let message = Data("Opening…".utf8)
        XCTAssertTrue(buffer.append(Data(link.utf8), from: .stderr).isEmpty)
        XCTAssertTrue(buffer.append(message.dropLast(), from: .stdout).isEmpty)
        XCTAssertEqual(buffer.append(message.suffix(1) + Data("\n".utf8), from: .stdout), ["Opening…"])
        XCTAssertEqual(buffer.append(Data("fixture\n".utf8), from: .stderr), [link + "fixture"])
        XCTAssertEqual(HarnessLoginOutput.sanitizeErrorMessage(buffer.snapshot(), provider: .codex), "[sign-in link]")

        XCTAssertTrue(buffer.append(Data("Error: ".utf8), from: .stderr).isEmpty)
        XCTAssertTrue(buffer.append(Data("Exiting".utf8), from: .stdout).isEmpty)
        XCTAssertTrue(buffer.append(Data((link + "fixture").utf8), from: .stderr).isEmpty)
        XCTAssertEqual(HarnessLoginOutput.sanitizeErrorMessage(buffer.snapshot(), provider: .codex), "Error: [sign-in link]")
    }

    func testExitCanBeatTheFirstReadWithoutLosingTheRedactedError() throws {
        let output = LoginOutputPipe()
        let writer = output.pipe.fileHandleForWriting
        defer { try? writer.close() }
        // No readiness callback has run yet. Keep the writer open as a
        // descendant could do after the login command has already exited.
        let line = "Error: opening https://example.invalid/sign-in?state=fixture"
        try writer.write(contentsOf: Data(line.utf8))
        let bytes = output.finish()
        let error = HarnessLoginOutput.sanitizeErrorMessage(String(decoding: bytes, as: UTF8.self), provider: .codex)
        XCTAssertEqual(error, "Error: opening [sign-in link]")
        XCTAssertTrue(output.finish().isEmpty)
        output.cancel()

        let cancelled = LoginOutputPipe()
        try cancelled.pipe.fileHandleForWriting.write(contentsOf: Data(line.utf8))
        cancelled.cancel()
        XCTAssertTrue(cancelled.finish().isEmpty)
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

    func testCancelTerminatesChildProcessAndRejectsDisallowedBrowserURL() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let bin = root.appendingPathComponent("bin")
        let home = root.appendingPathComponent("home")
        let pidFile = root.appendingPathComponent("child.pid")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let fakeClaude = bin.appendingPathComponent("claude")
        let script = """
        #!/bin/sh
        if [ "$1" = "auth" ] && [ "$2" = "login" ]; then
          echo $$ > \(ProfileLoginPlan.shellSingleQuote(pidFile.path))
          "$BROWSER" "https://evil.example.com/oauth?state=bad"
          sleep 30
          exit 0
        fi
        exit 0
        """
        try Data(script.utf8).write(to: fakeClaude)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeClaude.path)

        let plan = try ProfileLoginPlan.build(provider: .claude, label: "canceltest", homeDirectory: home.path)
        var openedURLs: [URL] = []
        var completed = false

        let runner = HarnessLoginRunner(configuration: .init(
            shellPath: "/bin/sh",
            shellArguments: ["-c"],
            environment: ["PATH": bin.path + ":/usr/bin:/bin"],
            openURL: { url in openedURLs.append(url) }
        ))

        runner.start(
            provider: .claude,
            plan: plan,
            onAuthURL: { _ in },
            onComplete: { _ in completed = true }
        )

        // Wait briefly for child PID to appear and browser URL poll to run.
        let deadline = Date().addingTimeInterval(3)
        while !fm.fileExists(atPath: pidFile.path) && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        XCTAssertTrue(openedURLs.isEmpty, "Disallowed browser host must never be opened")

        runner.cancel()
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        XCTAssertFalse(completed, "Cancelled run must not invoke onComplete")

        if let pidStr = try? String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           let pid = Int32(pidStr) {
            // Process should be gone (kill(pid, 0) fails with ESRCH).
            XCTAssertNotEqual(kill(pid, 0), 0, "Child CLI process should be terminated on cancel")
        }
    }
}
#endif
