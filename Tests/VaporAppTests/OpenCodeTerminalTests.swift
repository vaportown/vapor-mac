// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Foundation
import XCTest
@testable import VaporApp
import VaporMacCore

@MainActor
final class OpenCodeTerminalTests: XCTestCase {
    private let help = Data("  setup local --json   Request the Ollama terminal\n  setup auto --json    Request paid Auto\n".utf8)
    private let local = Data("{\"version\":1,\"source\":\"ollama\",\"status\":\"requested\"}\n".utf8)

    private func project() throws -> NearbyFolder.Root {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let url = base.appendingPathComponent("A project ' $(echo sample) 🛰", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        return try NearbyFolder.Root.selected(url)
    }

    #if DEBUG
    // Exercise both setup flows without starting a terminal or reading a person's clipboard.
    func testReviewFromFolderToTerminalAndRecoverAnUnknownResult() throws {
        let application = NSApplication.shared
        application.setActivationPolicy(.prohibited)
        guard application.activationPolicy() == .prohibited else { return XCTFail("Offscreen test only") }
        let folder = try project()
        let images = try SnapshotRenderer.renderOpenCode(to: folder.url, baseNow: 1_765_000_000)
        XCTAssertEqual(Set(images).count, 9)
    }

    func testHiddenWindowOrReplacedConnectionCannotLoseAnUnseenReceipt() async throws {
        let alternate = try XCTUnwrap(DaemonEndpoint.parse("http://studio.example:7845"))
        let store = SnapshotRenderer.makeStore(nowSecs: 1_765_000_000, tasks: [], mode: .local(.defaultLocal))
        XCTAssertFalse(store.allowConnections)
        let handoff = store.openCodeHandoff
        enum Leave: CaseIterable { case host, window, pane, section }
        let navigation = MainWindowModel(defaults: nil)
        navigation.showSettings(.general)
        for leave in Leave.allCases {
            store.isMainWindowOpen = true
            let visit = try XCTUnwrap(OpenCodeVisit(store, in: navigation))
            let result = await handoff.request(current: { OpenCodeVisit(store, in: navigation) == visit }) {
                switch leave {
                case .host:
                    store.connectionModeOverride = .local(alternate)
                    XCTAssertNil(OpenCodeVisit(store, in: navigation))
                    store.connectionModeOverride = .local(.defaultLocal)
                case .window:
                    store.isMainWindowOpen = false
                    store.isMainWindowOpen = true
                case .pane:
                    navigation.pane = .sessions
                    XCTAssertNil(OpenCodeVisit(store, in: navigation))
                    navigation.showSettings(.general)
                case .section:
                    navigation.settingsSection = .accounts
                    XCTAssertNil(OpenCodeVisit(store, in: navigation))
                    navigation.settingsSection = .general
                }
                return .requested
            }
            XCTAssertNil(result)
            XCTAssertTrue(store.usesManagedHostEndpoint)
            XCTAssertNotEqual(try XCTUnwrap(OpenCodeVisit(store, in: navigation)), visit)
            guard case .check(let id) = handoff.state else { return XCTFail("Lost the terminal request") }
            handoff.acknowledge(id)
            XCTAssertEqual(handoff.state, .ready)
        }
    }
    #endif

    // spec[verify ui.button.effect] spec[ref routing.filter.extra-billing]
    func testOnlyAcknowledgedSourceAndKnownOutcomeHaveMeaning() {
        typealias Status = OpenCodeTerminal.Status
        for source in [OpenCodeSource.local, .paid] {
            let service = source == .local ? "ollama" : "openrouter"
            for (status, result) in [("requested", Status.requested), ("blocked", .blocked),
                                     ("busy", .busy), ("review_required", .reviewRequired), ("unconfirmed", .unconfirmed)] {
                let wire = Data("{\"version\":1,\"source\":\"\(service)\",\"status\":\"\(status)\"}\n".utf8)
                let paidOnly = result == .busy || result == .reviewRequired
                XCTAssertEqual(Status.read(wire, for: source), source == .local && paidOnly ? .unconfirmed : result)
            }
        }
        XCTAssertEqual(Status.read(local, for: .paid), .unconfirmed)
        let line = String(decoding: local, as: UTF8.self)
        for invalid in ["", line + line, line + "private detail", String(line.dropLast()),
                        line.replacingOccurrences(of: "1,", with: "1.0,"),
                        line.replacingOccurrences(of: "1,", with: "2,"),
                        line.replacingOccurrences(of: "1,", with: "1,\"extra\":true,"),
                        line.replacingOccurrences(of: "1,", with: "1,\"version\":1,"),
                        line.replacingOccurrences(of: "requested", with: "started")] {
            XCTAssertEqual(Status.read(Data(invalid.utf8), for: .local), .unconfirmed)
        }
    }

    func testBlockedPersonAndStaleConnectionNeverLaunchOrReadSettings() async throws {
        let root = try project()
        for authorized in [true, false] {
            let result = await OpenCodeTerminal.open(.paid, in: root, current: { authorized }, authorize: {
                throw CancellationError()
            }, locate: { XCTFail("Looked for a CLI"); return "" }, run: { _, _ in
                XCTFail("Unexpected command"); return Data()
            })
            XCTAssertEqual(result, authorized ? .outsideSession : .changed)
        }
    }

    func testOlderPartialAndAmbiguousHelpOfferManualCommandsOnly() async throws {
        let root = try project()
        for old in ["setup local\nsetup auto", "setup local --json use local",
                    "setup local --json use local\nsetup auto --jsonx paid",
                    "a setup local --json line\nsetup auto --json use paid"] {
            var calls = [[String]]()
            let result = await OpenCodeTerminal.open(.local, in: root, current: { true }, authorize: {},
                                                     locate: { "/fixture" }) { _, command in
                calls.append(command.arguments)
                return Data(old.utf8)
            }
            XCTAssertEqual(calls, [["opencode", "--help"]])
            XCTAssertEqual(result, .manual)
        }
    }

    func testSwitchedHostOrReplacedFolderAfterHelpCannotStartATerminal() async throws {
        for replace in [true, false] {
            var active = true
            let root = try project()
            let result = await OpenCodeTerminal.open(.local, in: root, current: { active }, authorize: {},
                                                     locate: { "/fixture" }) { _, command in
                XCTAssertEqual(command.arguments, ["opencode", "--help"])
                if replace {
                    let other = root.url.deletingLastPathComponent().appendingPathComponent("moved")
                    try FileManager.default.moveItem(at: root.url, to: other)
                    try FileManager.default.createDirectory(at: root.url, withIntermediateDirectories: false)
                } else { active = false }
                return self.help
            }
            XCTAssertEqual(result, .changed)
        }
    }

    func testEveryUnknownReplyStopsAfterOneExplicitRequest() async throws {
        let root = try project()
        for source in [OpenCodeSource.local, .paid] {
            for fails in [false, true] {
                var calls = [[String]]()
                let result = await OpenCodeTerminal.open(source, in: root, current: { true }, authorize: {},
                                                         locate: { "/fixture" }) { path, command in
                    XCTAssertEqual(path, "/fixture")
                    calls.append(command.arguments)
                    if calls.count == 1 { return self.help }
                    if fails { throw URLError(.timedOut) }
                    return Data()
                }
                XCTAssertEqual(calls, [["opencode", "--help"],
                                       ["opencode", "setup", source == .local ? "local" : "auto", "--json"]])
                XCTAssertEqual(result, .unconfirmed)
            }
        }
    }

    func testCancellationNeedsReviewOnlyOnceTheSetupCommandMayHaveStarted() async throws {
        let root = try project()
        for source in [OpenCodeSource.local, .paid] {
            for duringHelp in [true, false] {
                let handoff = OpenCodeHandoff()
                var calls = [[String]]()
                let result = await Task { @MainActor in
                    await handoff.request(current: { true }) {
                        await OpenCodeTerminal.open(source, in: root, current: { true }, authorize: {},
                                                    locate: { "/fixture" }) { _, command in
                            calls.append(command.arguments)
                            if calls.count == 1 && !duringHelp { return self.help }
                            withUnsafeCurrentTask { $0?.cancel() }
                            return self.help
                        }
                    }
                }.value
                XCTAssertNil(result)
                XCTAssertEqual(handoff.needsCheck, !duringHelp)
                XCTAssertEqual(calls.count, duringHelp ? 1 : 2)
                if duringHelp { XCTAssertEqual(handoff.state, .ready) }
            }
        }
    }

    func testOnlyTheCurrentAcknowledgementAllowsAnotherRequest() async throws {
        let handoff = OpenCodeHandoff()
        func duplicate() async {
            let result = await handoff.request(current: { true }) {
                XCTFail("Repeated a terminal request")
                return .requested
            }
            XCTAssertNil(result)
        }
        var previous: UUID?
        for _ in 0..<2 {
            let result = await handoff.request(current: { true }) {
                XCTAssertEqual(handoff.state, .waiting)
                await duplicate()
                return .unconfirmed
            }
            XCTAssertNil(result)
            guard case .check(let id) = handoff.state else { return XCTFail("Missing review") }
            if let previous { handoff.acknowledge(previous) }
            await duplicate()
            XCTAssertEqual(handoff.state, .check(id))
            handoff.acknowledge(id)
            previous = id
        }
        for outcome in [OpenCodeTerminal.Status.manual, .changed, .outsideSession, .blocked, .busy, .reviewRequired, .requested] {
            let result = await handoff.request(current: { true }) { outcome }
            XCTAssertEqual(result, outcome)
            XCTAssertEqual(handoff.state, .ready)
        }
    }

    func testDisposableCLIReceivesOnlyReviewedDirectoryAndFixedFlags() async throws {
        let root = try project()
        let tool = root.url.deletingLastPathComponent().appendingPathComponent("fixture")
        let script = """
        #!/bin/sh
        set -eu
        if read -r body; then exit 81; fi
        if test "$#" = 2; then
            test "$1" = opencode && test "$2" = --help && test -z "${VAPOR_OPENCODE_PROJECT_ID+x}" || exit 84
            printf 'help'
            exit 0
        fi
        test "$#" = 4 && test "$1" = opencode && test "$2" = setup && test "$4" = --json || exit 82
        test "$3" = local || exit 83
        test "$VAPOR_OPENCODE_PROJECT_ID" = "\(root.identity)" || exit 85
        /bin/pwd -P
        """
        try Data(script.utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        let help = try await CloudHostLinker.runOpenCode(executable: tool.path, command: .help)
        XCTAssertEqual(help, Data("help".utf8))
        let answer = try await CloudHostLinker.runOpenCode(executable: tool.path, command: .open(.local, root))
        // Foundation may spell /private/var as /var even after resolving links.
        // Compare the physical directory that pwd reached, including its leaf.
        let path = try XCTUnwrap(String(data: answer, encoding: .utf8))
        XCTAssertEqual(path.filter(\.isNewline), "\n")
        XCTAssertTrue(path.hasSuffix("\n"))
        let observed = try NearbyFolder.Root.selected(URL(fileURLWithPath: String(path.dropLast())))
        XCTAssertEqual(observed.identity, root.identity)
        XCTAssertEqual(observed.url.lastPathComponent, root.url.lastPathComponent)
    }
}
