// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import AppKit
import SwiftUI
import VaporAgents
import VaporMacCore
import VaporUI
import XCTest
@testable import VaporApp

private actor ChatFixture: LocalAgentBackend {
    private(set) var downloads = 0
    private(set) var prompts: [LocalAgentPrompt] = []
    private var state: LocalAgentStatus.State
    private var holdFirstDownload: Bool
    private var holdNextAnswer = false
    private var failNextAnswer = false
    private var holdNextTest = false
    private var replies: [String] = []

    init(_ state: LocalAgentStatus.State = .ready, holdFirstDownload: Bool = false) {
        self.state = state
        self.holdFirstDownload = holdFirstDownload
    }

    func status() async throws -> LocalAgentStatus {
        LocalAgentStatus(modelID: "gemma-4-e2b", displayName: "Gemma 4 E2B", bytes: 3_583_086_498, state: state)
    }

    func prepare(progress: @escaping @Sendable (Double) -> Void) async throws {
        downloads += 1
        progress(0.41)
        if holdFirstDownload {
            holdFirstDownload = false
            try await Task.sleep(for: .seconds(10))
        }
        progress(1)
        state = .ready
    }

    func pause() { holdNextAnswer = true }
    func pauseTest() { holdNextTest = true }
    func releaseTest() { holdNextTest = false }
    func makeReady() { state = .ready }
    func stage(_ responses: [String]) { replies = responses }
    func fail() { failNextAnswer = true }

    func generate(_ prompt: LocalAgentPrompt, onText: @escaping @Sendable (String) -> Void) async throws -> String {
        prompts.append(prompt)
        if prompt.maxTokens == 16 {
            if holdNextTest {
                holdNextTest = false
                try await Task.sleep(for: .seconds(10))
            }
            return "Ready"
        }
        if failNextAnswer { failNextAnswer = false; throw AgentError.generationFailed }
        if !replies.isEmpty {
            let next = replies.removeFirst()
            onText(next)
            return next
        }
        let opening = "Keep the interview and trim the long pause."
        onText(opening)
        if holdNextAnswer {
            holdNextAnswer = false
            try await Task.sleep(for: .seconds(10))
        }
        let ending = "\n\n**Friday review**\n\nWhich take should open the video?"
        onText(ending)
        return opening + ending
    }
}

@MainActor
final class OnDeviceChatTests: XCTestCase {
    private func pool(_ chat: OnDeviceChat) -> PoolStore {
        PoolStore(environment: ["VAPOR_DAEMON_URL": DaemonEndpoint.defaultLocal.rawString, "VAPOR_MAC_LOG_PATH": "/dev/null"],
                  allowConnections: false, loadCloudToken: { XCTFail("Offline chat must skip account lookup."); return nil },
                  locateRex: { nil }, localChat: chat, runModelCLI: { _, _, _ in
                      XCTFail("A local draft must never start a hosted session.")
                      throw AgentError.providerUnavailable
                  })
    }

    private func waitFor(_ done: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !done(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(8)) }
        guard done() else { throw SnapshotRenderer.failure("The local chat did not finish the expected step.") }
    }

    private func finish(_ chat: OnDeviceChat) async throws {
        try await waitFor { chat.activity == .idle && chat.operation == nil }
    }

    func testSharedServiceCannotStartFromAWrappedSession() {
        XCTAssertTrue(OnDeviceHost.permitsListener { _ in false })
        for key in ["VAPOR_SESSION_ID", "VAPOR_ACCOUNT_ID", "VAPOR_TASK_ID",
                    "VAPOR_SESSION_TOKEN", "VAPOR_SESSION_CREDENTIAL", "VAPOR_SESSION_LINK_CREDENTIAL"] {
            XCTAssertFalse(OnDeviceHost.permitsListener { $0 == key })
        }
    }

    func testSetupLinkHasNoPromptOrSideEffects() {
        for url in ["vapor://on-device/start", "vapor://on-device?prompt=hello", "https://on-device",
                    "vapor://name@on-device", "vapor://on-device#download", "vapor://on-device/"] {
            XCTAssertFalse(OnDeviceHost.acceptsSetup([URL(string: url)!]))
        }
        let setup = URL(string: "vapor://on-device")!
        XCTAssertFalse(OnDeviceHost.acceptsSetup([setup, setup]))
        XCTAssertTrue(OnDeviceHost.acceptsSetup([setup]))
    }

    func testBundleAdvertisesTheCurrentLocalProtocol() throws {
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let bundler = try String(contentsOf: repository.appendingPathComponent("scripts/bundle-app.sh"), encoding: .utf8)
        XCTAssertTrue(bundler.contains("<key>VaporAgentsProtocolVersion</key>\n  <integer>\(AgentClient.protocolVersion)</integer>"))
    }

    func testKeyboardChoicePreservesTheSessionProviderAndUnsentPrompt() async throws {
        let backend = ChatFixture()
        let chat = OnDeviceChat(host: OnDeviceHost(backend: backend))
        let store = pool(chat)
        let menus = VaporOverlayCoordinator()
        store.dispatchPrompt = "Draft for the session"
        store.modelPreference = .init(choice: .astra, ultra: true)
        store.openModelPicker(in: menus, inMenu: true)
        XCTAssertTrue(menus.handleHardwareKey(.end))
        XCTAssertTrue(menus.handleHardwareKey(".", modifiers: .command))
        XCTAssertTrue(menus.handleHardwareKey(.return))
        XCTAssertTrue(chat.showsPanel)
        XCTAssertFalse(menus.isMenuOpen)
        XCTAssertEqual(store.modelPreference, .init(choice: .astra, ultra: true))
        XCTAssertTrue(chat.draft.isEmpty)
        chat.draft = "For this Mac only"
        store.leaveLocalChat()
        XCTAssertEqual(store.dispatchPrompt, "Draft for the session")
        var openedWindow = false
        store.onOpenLocalWindow = { openedWindow = true }
        store.openModelPicker(in: menus)
        XCTAssertTrue(menus.handleHardwareKey(.end))
        XCTAssertTrue(menus.handleHardwareKey(.space))
        XCTAssertTrue(openedWindow)
        XCTAssertFalse(chat.showsPanel)
        XCTAssertEqual(chat.draft, "For this Mac only")
        let prompts = await backend.prompts
        XCTAssertTrue(prompts.isEmpty)
    }

    func testInterruptedReplyAndFailurePreserveNewTypingAndNeverRetry() async throws {
        let backend = ChatFixture()
        let chat = OnDeviceChat(host: OnDeviceHost(backend: backend))
        chat.refresh()
        try await finish(chat)
        await backend.pause()
        chat.draft = "First question"
        chat.send()
        chat.draft = "Follow-up draft"
        chat.send()
        try await waitFor { !chat.partial.isEmpty }
        XCTAssertTrue(chat.escape())
        try await finish(chat)
        XCTAssertEqual(chat.turns.count, 1)
        XCTAssertFalse(try XCTUnwrap(chat.turns.first).complete)
        XCTAssertEqual(chat.draft, "Follow-up draft")
        await backend.fail()
        chat.send()
        try await finish(chat)
        XCTAssertEqual(chat.draft, "Follow-up draft")
        XCTAssertNotNil(chat.feedback)
        let prompts = await backend.prompts
        XCTAssertEqual(prompts.map(\.user), ["First question", "Follow-up draft"])
        let count = await backend.downloads
        XCTAssertEqual(count, 0)
        chat.confirmsClear = true
        XCTAssertTrue(chat.escape())
        XCTAssertEqual(chat.draft, "Follow-up draft")
        chat.startOver()
        XCTAssertTrue(chat.turns.isEmpty)
        XCTAssertTrue(chat.draft.isEmpty)
    }

    func testMemoryRecoveryLeavesTheDraftLocalAndRequiresAnotherSend() async throws {
        let backend = ChatFixture(.insufficientMemory)
        let chat = OnDeviceChat(host: OnDeviceHost(backend: backend))
        chat.draft = "Keep this draft."
        chat.refresh()
        try await finish(chat)
        XCTAssertEqual(chat.status?.state, .insufficientMemory)
        XCTAssertFalse(chat.canSend)
        chat.send()
        chat.prepare()
        XCTAssertNil(chat.operation)
        await backend.makeReady()
        chat.refresh()
        try await finish(chat)
        XCTAssertTrue(chat.canSend)
        XCTAssertEqual(chat.draft, "Keep this draft.")
        let downloads = await backend.downloads
        let prompts = await backend.prompts
        XCTAssertEqual(downloads, 0)
        XCTAssertTrue(prompts.isEmpty)
    }

    func testCancelDuringProbeKeepsTheInstallAndOversizedQuestionsStayInTheEditor() async throws {
        let backend = ChatFixture(.available)
        let chat = OnDeviceChat(host: OnDeviceHost(backend: backend))
        chat.refresh()
        try await finish(chat)
        await backend.pauseTest()
        chat.prepare()
        try await waitFor { chat.activity == .testing }
        chat.stop()
        try await finish(chat)
        XCTAssertTrue(chat.isReady)
        XCTAssertFalse(chat.tested)
        await backend.releaseTest()
        chat.testOffline()
        try await finish(chat)
        XCTAssertTrue(chat.tested)
        let count = await backend.downloads
        XCTAssertEqual(count, 1)
        let message = String(repeating: "💻", count: 16_385)
        chat.draft = message
        chat.send()
        try await finish(chat)
        XCTAssertEqual(chat.draft, message)
        XCTAssertTrue(chat.turns.isEmpty)
        XCTAssertNotNil(chat.feedback)
        let prompts = await backend.prompts
        XCTAssertTrue(prompts.allSatisfy { $0.maxTokens == 16 })
    }

    func testFollowUpUsesLocalHistoryUntilNewChat() async throws {
        let backend = ChatFixture()
        let chat = OnDeviceChat(host: OnDeviceHost(backend: backend))
        chat.refresh()
        try await finish(chat)
        for index in 1...14 {
            chat.draft = "Question #\(index)."
            chat.send()
            try await finish(chat)
        }
        let prompts = await backend.prompts
        guard prompts.count == 14 else { return XCTFail("Expected one prompt for each follow-up.") }
        XCTAssertTrue(prompts[1].user.contains("Question #1."))
        XCTAssertTrue(prompts[1].user.contains("Friday review"))
        XCTAssertFalse(prompts[13].user.contains("Question #1."))
        XCTAssertTrue(prompts[13].user.contains("Question #13."))
        XCTAssertTrue(chat.omittedEarlierTurns)
        chat.startOver()
        chat.draft = "Fresh question"
        chat.send()
        try await finish(chat)
        let latest = await backend.prompts.last
        XCTAssertEqual(latest?.user, "Fresh question")
    }

    private func offscreen<Content: View>(_ view: Content, _ size: CGSize) -> NSWindow {
        let host = NSHostingView(rootView: view.environment(\.accessibilityEnabled, true)
            .transaction { $0.disablesAnimations = true })
        host.sizingOptions = []
        host.wantsLayer = true
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: SnapshotRenderer.snapshotAppearance)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return window
    }

    private func press(_ id: String, in host: NSView) throws {
        let button = try SnapshotRenderer.element(in: host, id: id, enabled: true)
        XCTAssertEqual(button.accessibilityPerformPress?(), true, id)
    }

    private func checkpoint(_ name: String, in host: NSView) async throws {
        XCTAssertFalse(try XCTUnwrap(host.window).isVisible)
        guard let directory = ProcessInfo.processInfo.environment["VLINT_WALK_DIR"] else { return }
        // The progress fill animates for 120 ms. Wait for it to reach the displayed percentage.
        try await Task.sleep(for: .milliseconds(name == "local-progress" ? 220 : 80))
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        let output = URL(fileURLWithPath: directory).appendingPathComponent(name + ".png")
        try SnapshotRenderer.writePNG(host, to: output, size: host.bounds.size)
    }

    private func editor(in view: NSView) -> VaporComposerTextView? {
        if let editor = view as? VaporComposerTextView, editor.isTextOnly { return editor }
        for child in view.subviews { if let value = editor(in: child) { return value } }
        return nil
    }

    // spec[verify settings.local-models.hidden] spec[verify ui.action.primary]
    func testSetUpStopRetryAndAskFromTheOfflinePanel() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        XCTAssertEqual(NSApplication.shared.activationPolicy(), .prohibited)
        VaporFonts.register()
        let backend = ChatFixture(.available, holdFirstDownload: true)
        let chat = OnDeviceChat(host: OnDeviceHost(backend: backend))
        let store = pool(chat)
        store.dispatchPrompt = "Keep this session draft"
        let menus = VaporOverlayCoordinator()
        let panel = offscreen(SnapshotRenderer.makeRoot(store: store, overlayCoordinator: menus),
                              CGSize(width: VaporTheme.panelWidth, height: VaporTheme.panelHeight))
        defer { panel.close() }
        let view = try XCTUnwrap(panel.contentView)
        _ = try SnapshotRenderer.element(in: view, id: "vapor.offline.chat.help")
        try press("vapor.dispatch.offline", in: view)
        try await waitFor { chat.status?.state == .available }
        let initialPrompts = await backend.prompts
        XCTAssertTrue(initialPrompts.isEmpty)
        XCTAssertTrue(chat.draft.isEmpty)
        XCTAssertTrue(store.visiblePendingDispatches.isEmpty)
        XCTAssertEqual(store.dispatchPrompt, "Keep this session draft")
        try await checkpoint("local-offer", in: view)
        let reads = await backend.downloads
        XCTAssertEqual(reads, 0)
        try press("vapor.local.download", in: view)
        try await waitFor { chat.progress == 0.41 }
        try await checkpoint("local-progress", in: view)
        try press("vapor.local.stop", in: view)
        try await finish(chat)
        XCTAssertNotNil(chat.feedback)
        try await checkpoint("local-retry", in: view)
        try press("vapor.local.download", in: view)
        try await finish(chat)
        XCTAssertTrue(chat.tested)
        XCTAssertTrue(chat.isReady)
        let downloads = await backend.downloads
        XCTAssertEqual(downloads, 2)
        let prompts = await backend.prompts
        XCTAssertEqual(prompts.count, 1)
        XCTAssertFalse(try XCTUnwrap(prompts.first).user.contains("session draft"))
        try await checkpoint("local-ready", in: view)
        try press("vapor.local.example.notes", in: view)
        let field = try XCTUnwrap(editor(in: view))
        try await waitFor { field.string.contains("notes") }
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let note = "Review the cut on Friday. Keep the interview. Trim the long pause."
        pasteboard.setString(note, forType: .string)
        field.setSelectedRange(NSRange(location: field.string.utf16.count, length: 0))
        field.pasteTextOnly(from: pasteboard)
        try await waitFor { chat.draft.contains(note) }
        VaporComposerTextView.submit(in: panel)
        XCTAssertTrue(chat.draft.contains(note), "A session keyboard event cannot submit to offline chat.")
        try press("vapor.local.send", in: view)
        try await finish(chat)
        XCTAssertTrue(try XCTUnwrap(chat.turns.first).answer.contains("Friday review"))
        XCTAssertTrue(store.visiblePendingDispatches.isEmpty)
        XCTAssertEqual(store.dispatchPrompt, "Keep this session draft")
        try press("vapor.local.verified", in: view)
        try await finish(chat)
        let latest = await backend.prompts.last
        XCTAssertEqual(latest?.maxTokens, 16)
        XCTAssertFalse(try XCTUnwrap(latest).user.contains(note))
        XCTAssertTrue(chat.tested)
        XCTAssertEqual(chat.turns.count, 1)
        try await checkpoint("local-answer", in: view)

        var relaunched = false
        store.showNotice(UpdateHoldNotices.askAgain(forChat: true, relaunchNow: { relaunched = true }, keepWaiting: {}))
        try await checkpoint("local-update", in: view)
        try press("vapor.notice.dismiss", in: view)
        XCTAssertNil(store.notice)
        XCTAssertFalse(relaunched)
        XCTAssertEqual(chat.turns.count, 1)

        var expanded = false
        store.onOpenLocalWindow = { expanded = true }
        try press("vapor.local.expand", in: view)
        XCTAssertTrue(expanded)
        for width in [320, 720] {
            let window = offscreen(OnDeviceWindowContent(chat: chat, menus: VaporOverlayCoordinator()),
                                   CGSize(width: width, height: width == 320 ? 400 : 560))
            defer { window.close() }
            let content = try XCTUnwrap(window.contentView)
            _ = try SnapshotRenderer.element(in: content, id: "vapor.local.copy")
            try await checkpoint("local-window-\(width)", in: content)
        }
        try press("vapor.local.new", in: view)
        try press("vapor.local.clear", in: view)
        XCTAssertTrue(chat.turns.isEmpty)
        try press("vapor.local.back", in: view)
        XCTAssertFalse(chat.showsPanel)
        XCTAssertEqual(store.dispatchPrompt, "Keep this session draft")
    }

    func testCancellingFolderSelectionReturnsToTheDraftWithoutUsingTheModel() async throws {
        let backend = ChatFixture()
        var requests = 0
        let chat = OnDeviceChat(host: OnDeviceHost(backend: backend), selectFolder: { complete in
            requests += 1
            complete(nil)
            return nil
        })
        let store = pool(chat)
        chat.showsPanel = true
        chat.refresh()
        try await finish(chat)
        chat.draft = "Where is the playback rate set?"
        let previousFocus = chat.focus
        chat.chooseFolder()
        XCTAssertEqual(requests, 1)
        XCTAssertFalse(store.isChoosingFiles)
        XCTAssertNil(chat.folder)
        XCTAssertTrue(chat.canChooseFolder)
        XCTAssertTrue(chat.showsPanel)
        XCTAssertGreaterThan(chat.focus, previousFocus)
        XCTAssertEqual(chat.draft, "Where is the playback rate set?")
        XCTAssertTrue(chat.canSend)
        let prompts = await backend.prompts
        XCTAssertTrue(prompts.isEmpty)
    }

    func testRelaunchWaitsAcrossTheTransitionFromTypingToAnswering() async throws {
        let backend = ChatFixture()
        let chat = OnDeviceChat(host: OnDeviceHost(backend: backend))
        chat.refresh()
        try await finish(chat)
        XCTAssertFalse(chat.holdsRelaunch)
        let gate = UpdateRecordingGate()
        gate.localChat = chat
        var relaunches = 0
        let question = "What should I cut first?"
        chat.draft = question
        XCTAssertTrue(gate.shouldPostpone { relaunches += 1 })
        await backend.pause()
        chat.send()
        try await waitFor { !chat.partial.isEmpty }
        XCTAssertTrue(chat.draft.isEmpty)
        XCTAssertEqual(relaunches, 0)
        XCTAssertTrue(gate.isHoldingAnUpdate)
        chat.stop()
        try await finish(chat)
        XCTAssertEqual(chat.draft, question)
        XCTAssertTrue(gate.isHoldingAnUpdate)
        chat.startOver()
        try await waitFor { relaunches == 1 }
        XCTAssertFalse(gate.isHoldingAnUpdate)
        XCTAssertFalse(chat.holdsRelaunch)
    }

    func testRejectedToolCallPreservesTheEarlierReadAndLeavesTheProjectAlone() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Engine.swift")
        let original = Data("let speed = 2\n".utf8)
        try original.write(to: source)
        let backend = ChatFixture()
        let chat = OnDeviceChat(host: OnDeviceHost(backend: backend))
        chat.refresh()
        try await finish(chat)
        chat.attach(root)
        try await finish(chat)
        await backend.stage([
            #"{"text":"","tool_calls":[{"name":"read_file","arguments":{"path":"Engine.swift"}}]}"#,
            #"{"text":"","tool_calls":[{"name":"propose_edit","arguments":{"path":"Engine.swift","old":"speed = 2","new":"speed = 3"}}]}"#
        ])
        let question = "What is the default speed?"
        chat.draft = question
        chat.send()
        try await finish(chat)
        let turn = try XCTUnwrap(chat.turns.last)
        XCTAssertFalse(turn.complete)
        XCTAssertTrue(turn.actions.contains { $0.contains("Engine.swift") })
        XCTAssertFalse(turn.answer.contains("propose_edit"))
        XCTAssertEqual(chat.draft, question)
        XCTAssertNil(chat.folder?.proposal)
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    func testEachFileNeedsItsOwnReviewAndUndoUsesTheActualEditOrder() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let names = ["Intro.swift", "Outro.swift"]
        let initial = "let speed = 2\n"
        for name in names { try Data(initial.utf8).write(to: root.appendingPathComponent(name)) }
        func read(_ name: String) throws -> String { try String(contentsOf: root.appendingPathComponent(name), encoding: .utf8) }
        let backend = ChatFixture()
        let chat = OnDeviceChat(host: OnDeviceHost(backend: backend))
        chat.refresh()
        try await finish(chat)
        chat.attach(root)
        try await finish(chat)
        let folder = try XCTUnwrap(chat.folder)
        folder.suggestEdits = true
        await backend.stage([#"{"edits":[{"path":"Intro.swift","old":"speed = 2","new":"speed = 1"},{"path":"Outro.swift","old":"speed = 2","new":"speed = 1"}]}"#])
        chat.draft = "In Intro.swift and Outro.swift, set the speed to one."
        chat.send()
        try await finish(chat)
        let first = try XCTUnwrap(folder.proposal)
        XCTAssertEqual(folder.proposals.count, 2)
        XCTAssertFalse(first.validation.isEmpty)
        folder.next()
        let second = try XCTUnwrap(folder.proposal)
        XCTAssertNotEqual(first.path, second.path)
        chat.apply(first.id)
        XCTAssertNil(chat.operation)
        chat.apply(second.id)
        try await finish(chat)
        XCTAssertFalse(folder.showsReview)
        XCTAssertEqual(try read(second.path), "let speed = 1\n")
        XCTAssertEqual(try read(first.path), initial)
        chat.apply(first.id)
        XCTAssertNil(chat.operation, "Applying a second file requires reopening its review.")
        folder.showsReview = true
        chat.apply(first.id)
        try await finish(chat)
        XCTAssertEqual(folder.undoPath, first.path)
        chat.undo()
        try await finish(chat)
        XCTAssertEqual(try read(first.path), initial)
        XCTAssertEqual(folder.undoPath, second.path)
        chat.undo()
        try await finish(chat)
        XCTAssertEqual(try read(second.path), initial)
        XCTAssertNil(folder.undoPath)
    }

    func testReadReviewApplyUndoAndRejectStaleEdits() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        XCTAssertEqual(NSApplication.shared.activationPolicy(), .prohibited)
        VaporFonts.register()
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = scratch.appendingPathComponent("MovieKit")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let file = root.appendingPathComponent("Playback.swift")
        let initial = "struct Playback {\n    let rate = 2\n}\n"
        let edited = initial.replacingOccurrences(of: "rate = 2", with: "rate = 1")
        try Data(initial.utf8).write(to: file)
        func read() throws -> String { try String(contentsOf: file, encoding: .utf8) }
        let lookup = #"{"text":"","tool_calls":[{"name":"find_text","arguments":{"query":"rate"}}]}"#
        let source = #"{"text":"","tool_calls":[{"name":"read_file","arguments":{"path":"Playback.swift"}}]}"#
        let answer = #"{"text":"The default rate is 2.","tool_calls":[]}"#
        let proposal = #"{"text":"Use normal playback speed.","tool_calls":[{"name":"propose_edit","arguments":{"path":"Playback.swift","old":"rate = 2","new":"rate = 1"}}]}"#
        let backend = ChatFixture()
        let chat = OnDeviceChat(host: OnDeviceHost(backend: backend), selectFolder: { complete in
            complete(root)
            return nil
        })
        let store = pool(chat)
        store.localChat.showsPanel = true
        let panel = offscreen(SnapshotRenderer.makeRoot(store: store, overlayCoordinator: VaporOverlayCoordinator()),
                              CGSize(width: VaporTheme.panelWidth, height: VaporTheme.panelHeight))
        defer { panel.close() }
        let view = try XCTUnwrap(panel.contentView)
        try await waitFor { chat.isReady }
        try press("vapor.local.folder", in: view)
        try await finish(chat)
        let folder = try XCTUnwrap(chat.folder)
        XCTAssertEqual(folder.mode, .readOnly)
        let pending = await backend.prompts
        XCTAssertTrue(pending.isEmpty)
        try await checkpoint("folder-read-only", in: view)

        await backend.stage([lookup, source, answer])
        chat.draft = "What is the playback rate?"
        chat.send()
        try await finish(chat)
        XCTAssertEqual(chat.turns.last?.answer, "The default rate is 2.")
        XCTAssertEqual(chat.turns.last?.actions.count, 2)
        let calls = await backend.prompts
        XCTAssertEqual(calls.count, 3)
        XCTAssertFalse(calls.contains { $0.user.contains("propose_edit") || $0.user.contains(root.path) })
        XCTAssertEqual(try read(), initial)
        try await checkpoint("folder-actions", in: view)
        try press("vapor.local.suggestions", in: view)
        try await waitFor { folder.suggestEdits }
        func request() async throws {
            await backend.stage([source, proposal])
            chat.draft = "Set the playback rate to 1."
            chat.send()
            try await finish(chat)
            XCTAssertTrue(folder.showsReview)
        }
        try await request()
        let first = try XCTUnwrap(folder.proposal)
        XCTAssertEqual(first.before, initial)
        XCTAssertEqual(first.after, edited)
        XCTAssertEqual(try read(), initial)
        try await checkpoint("folder-review", in: view)
        let narrow = offscreen(OnDeviceWindowContent(chat: chat, menus: VaporOverlayCoordinator()),
                               CGSize(width: 320, height: 400))
        defer { narrow.close() }
        let content = try XCTUnwrap(narrow.contentView)
        try press("vapor.local.version.before", in: content)
        try await checkpoint("folder-before", in: content)
        try press("vapor.local.version.after", in: content)
        try await checkpoint("folder-after", in: content)
        XCTAssertTrue(chat.escape())
        chat.apply(first.id)
        chat.draft = "Queued question"
        XCTAssertFalse(chat.canSend)
        XCTAssertEqual(try read(), initial)
        try press("vapor.local.review", in: view)
        try await waitFor { folder.showsReview }
        try press("vapor.local.apply", in: view)
        try await finish(chat)
        XCTAssertEqual(try read(), edited)
        XCTAssertEqual(folder.undoPath, "Playback.swift")
        try await checkpoint("folder-saved", in: view)
        try press("vapor.local.undo", in: view)
        try await finish(chat)
        XCTAssertEqual(try read(), initial)
        XCTAssertNil(folder.undoPath)
        XCTAssertEqual(chat.draft, "Queued question")
        try await request()
        chat.apply(first.id)
        XCTAssertEqual(try read(), initial)
        try press("vapor.local.discard", in: view)
        try await finish(chat)
        XCTAssertNil(folder.proposal)
        try await request()
        try Data("My newer edit".utf8).write(to: file)
        try press("vapor.local.apply", in: view)
        try await finish(chat)
        XCTAssertEqual(try read(), "My newer edit")
        XCTAssertEqual(chat.feedback, LocalCodingError.staleFile.errorDescription)
        XCTAssertNil(folder.proposal)
        XCTAssertNil(folder.undoPath)
        try await checkpoint("folder-stale", in: view)

        let files = ["Intro.swift", "Outro.swift"]
        for name in files {
            try Data(initial.utf8).write(to: root.appendingPathComponent(name))
        }
        func readSource(_ name: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)
        }
        await backend.stage([#"{"edits":[{"path":"Intro.swift","old":"rate = 2","new":"rate = 1"},{"path":"Outro.swift","old":"rate = 2","new":"rate = 1"}]}"#])
        chat.draft = "Set the playback rate to 1 in Intro.swift and Outro.swift."
        chat.send()
        try await finish(chat)
        XCTAssertEqual(folder.proposals.count, 2)
        let untouched = try XCTUnwrap(folder.proposal)
        try press("vapor.local.next", in: content)
        let chosen = try XCTUnwrap(folder.proposal)
        XCTAssertNotEqual(chosen.path, untouched.path)
        try await checkpoint("folder-pair", in: content)
        try press("vapor.local.reviewFolder", in: content)
        _ = try SnapshotRenderer.element(in: content, id: "vapor.local.reviewFolder", text: "Expanded")
        try press("vapor.local.reviewBack", in: content)
        XCTAssertFalse(folder.showsReview)
        XCTAssertEqual(folder.proposals.count, 2)
        XCTAssertEqual(try readSource(chosen.path), initial)
        try press("vapor.local.review", in: view)
        try await waitFor { folder.showsReview }
        XCTAssertEqual(folder.proposal?.id, chosen.id)
        try press("vapor.local.apply", in: content)
        try await finish(chat)
        XCTAssertFalse(folder.showsReview)
        XCTAssertEqual(folder.proposals, [untouched])
        XCTAssertEqual(try readSource(chosen.path), edited)
        XCTAssertEqual(try readSource(untouched.path), initial)
        try await checkpoint("folder-pending", in: view)
        try press("vapor.local.review", in: view)
        try await waitFor { folder.showsReview }
        try press("vapor.local.discard", in: view)
        try await finish(chat)
        try press("vapor.local.undo", in: view)
        try await finish(chat)
        for name in files { XCTAssertEqual(try readSource(name), initial) }
        XCTAssertEqual(try read(), "My newer edit")
        chat.startOver()
        XCTAssertNil(chat.folder)
        XCTAssertTrue(chat.turns.isEmpty)
    }
}
#endif
