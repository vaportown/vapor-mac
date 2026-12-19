// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Observation
import VaporAgents

/// Shared by the panel and the window. This draft and these turns never enter
/// session dispatch, history imports, automatic summaries, or the flight recorder.
@MainActor
@Observable
final class OnDeviceChat {
    enum Activity: Equatable { case idle, checking, downloading, testing, answering, stopping, opening, editing }
    private enum Step: Sendable { case text(String), action(String) }

    struct Turn: Identifiable, Equatable, Sendable {
        let id = UUID()
        let question: String
        let answer: String
        let complete: Bool
        let actions: [String]
        // Record decisions after the model's reply. These belong to the person
        // and never enter the model's answer, Copy, or the conversation history sent with another question.
        var decisions: [FileDecision] = []
        var newFile: String?
    }

    let host: OnDeviceHost
    var showsPanel = false
    var confirmsClear = false
    typealias SelectFolder = @MainActor (@escaping @MainActor (URL?) -> Void) -> NSOpenPanel?
    let selectFolder: SelectFolder
    var chooser: NSOpenPanel?
    var folder: OnDeviceFolder?
    var draft = ""
    var feedback: String?
    private(set) var status: LocalAgentStatus?
    private(set) var tested = false
    private(set) var activity = Activity.idle
    private(set) var progress: Double = 0
    private(set) var turns: [Turn] = []
    private(set) var question: String?
    private(set) var partial = ""
    private(set) var actions: [String] = []
    private(set) var omittedEarlierTurns = false
    private(set) var document = UUID()
    private(set) var focus = 0
    @ObservationIgnored private(set) var operation: Task<Void, Never>?

    /// Prompts, staged edits and undo receipts stay in this process. A scheduled
    /// update must not persist them in the session draft or silently discard them.
    var holdsRelaunch: Bool {
        if !draft.isEmpty || !turns.isEmpty || chooser != nil || folder != nil { return true }
        switch activity {
        case .idle, .checking: return false
        case .opening, .editing, .downloading, .testing, .answering, .stopping: return true
        }
    }

    var pendingFileChange: Task<Void, Never>? { activity == .editing ? operation : nil }

    init(host: OnDeviceHost = OnDeviceHost(), selectFolder: @escaping SelectFolder = OnDeviceFolder.pick) {
        self.host = host
        self.selectFolder = selectFolder
    }

    var isReady: Bool { status?.state == .ready }
    var canStop: Bool { activity == .testing || activity == .downloading || activity == .answering }
    var canSend: Bool {
        activity == .idle && isReady && chooser == nil && !confirmsClear && folder?.proposal == nil
            && folder?.composing != true && folder?.removal == nil
            && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func focusEditor() { focus &+= 1 }

    func record(_ decision: FileDecision) {
        guard let index = turns.indices.last else { return }
        turns[index].decisions.append(decision)
    }

    func recordProposal(for path: String, instruction: String) {
        turns.append(Turn(question: instruction, answer: "", complete: true, actions: [], newFile: path))
        tested = true
    }

    func refresh() {
        run(.checking) { chat in
            let latest = try await chat.host.client().localStatus()
            try Task.checkCancellation()
            if chat.status != latest { chat.tested = false }
            chat.status = latest
            if chat.isReady { chat.focusEditor() }
        }
    }

    func prepare() {
        guard let offer = status, offer.state == .available || offer.state == .damaged else { return }
        run(.downloading) { chat in
            chat.progress = 0
            let (updates, writer) = AsyncStream<Double>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let display = Task {
                for await value in updates {
                    guard !Task.isCancelled else { return }
                    if value.isFinite { chat.progress = min(1, max(chat.progress, value)) }
                    do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                }
            }
            defer { writer.finish(); display.cancel() }
            try await chat.host.prepare(offer) { writer.yield($0) }
            try Task.checkCancellation()
            chat.progress = 1
            chat.status = try await chat.host.client().localStatus()
            try Task.checkCancellation()
            chat.activity = .testing
            try await chat.verify()
        }
    }

    func testOffline() {
        guard isReady else { return }
        run(.testing) { try await $0.verify() }
    }

    private func verify() async throws {
        tested = false
        let verified = try await host.client().verifyLocal()
        try Task.checkCancellation()
        status = verified
        tested = true
        focusEditor()
    }

    func stop() {
        guard canStop else { return }
        activity = .stopping
        operation?.cancel()
    }

    func escape() -> Bool {
        if confirmsClear { confirmsClear = false; return true }
        if let folder, folder.showsReview {
            if activity == .idle { folder.showsReview = false }
            return true
        }
        if canStop { stop(); return true }
        if let folder, folder.composing || folder.removal != nil {
            leaveFile()
            return true
        }
        return activity == .stopping
    }

    /// Only intercept a direct request for execution. Pasted output, file
    /// questions and requests for instructions can still go to the model.
    private static func requestsTestRun(_ text: String) -> Bool {
        let punctuation = CharacterSet(charactersIn: "\u{60}'\".,!?")
        var words = text.prefix(240).lowercased().split(whereSeparator: \.isWhitespace)
            .map { $0.trimmingCharacters(in: punctuation) }.prefix(12)
        if let word = words.first, ["can", "could", "would", "will"].contains(word),
           words.dropFirst().first == "you" {
            words = words.dropFirst(2)
        }
        if words.first == "please" { words = words.dropFirst() }
        guard let verb = words.first, ["run", "rerun", "execute"].contains(verb) else { return false }
        let modifiers = ["the", "all", "my", "our", "these", "unit", "integration", "swift", "cargo", "npm", "xcodebuild"]
        let target = words.dropFirst().drop(while: { modifiers.contains($0) }).first
        return target == "test" || target == "tests" || target == "pytest"
    }

    func send() {
        guard canSend else { return }
        if Self.requestsTestRun(draft) {
            feedback = folder == nil
                ? "Offline chat can’t run tests. Paste the failure here, or choose Folder… in a new chat to inspect a file."
                : "Offline chat can’t run tests. Name a source file to inspect or paste the failure here."
            focusEditor()
            return
        }
        let prompt = draft
        draft = ""
        question = prompt
        partial = ""
        document = UUID()
        focusEditor()
        run(.answering) { chat in
            let (updates, writer) = AsyncStream<Step>.makeStream()
            let display = Task {
                var text = ""
                var next = ContinuousClock.now
                for await step in updates {
                    guard !Task.isCancelled else { return }
                    guard case .text(let chunk) = step else {
                        if case .action(let action) = step { chat.actions.append(action) }
                        continue
                    }
                    text += chunk
                    if ContinuousClock.now >= next {
                        chat.partial = text
                        next = .now.advanced(by: .milliseconds(32))
                    }
                }
                chat.partial = text
            }
            let answer: String
            var proposals: [LocalCodingProposal] = []
            do {
                if let folder = chat.folder {
                    let following = folder.following
                    folder.following = nil
                    let client = await chat.host.client()
                    let completed = chat.turns.filter { $0.complete && $0.newFile == nil }
                    chat.omittedEarlierTurns = completed.count > 4
                    let history = completed.suffix(4).map { LocalCodingExchange(question: $0.question, answer: $0.answer) }
                    let reply = try await folder.workspace.run(
                        prompt, client: client, history: history, following: following,
                        mode: folder.mode, maxFiles: 4,
                        onText: { writer.yield(.text($0)) }, onActivity: { writer.yield(.action($0)) })
                    try Task.checkCancellation()
                    proposals = reply.proposals
                    answer = reply.answer
                } else {
                    let (client, preview, omitted) = try await chat.host.preview(question: prompt, turns: chat.turns)
                    try Task.checkCancellation()
                    chat.omittedEarlierTurns = omitted
                    let reply = try await client.complete(preview) { writer.yield(.text($0)) }
                    answer = reply.text
                }
            } catch {
                // Keep the tool history even if a later step fails or the person stops the reply.
                writer.finish()
                await display.value
                throw error
            }
            writer.finish()
            await display.value
            try Task.checkCancellation()
            chat.folder?.proposals = proposals
            chat.folder?.showsReview = !proposals.isEmpty
            chat.turns.append(Turn(question: prompt, answer: answer, complete: true, actions: chat.actions))
            chat.tested = true
        }
    }

    func startOver() {
        guard activity == .idle, chooser == nil else { return }
        folder = nil
        confirmsClear = false
        document = UUID()
        turns.removeAll()
        draft = ""
        omittedEarlierTurns = false
        feedback = nil
        focusEditor()
    }

    func run(_ start: Activity, body: @escaping @MainActor (OnDeviceChat) async throws -> Void) {
        guard operation == nil else { return }
        activity = start
        feedback = nil
        operation = Task { [weak self] in
            guard let self else { return }
            defer {
                question = nil
                partial = ""
                actions.removeAll()
                activity = .idle
                operation = nil
            }
            do {
                try Task.checkCancellation()
                try await body(self)
            } catch {
                let stopped = Task.isCancelled || error is CancellationError
                if let question {
                    if let folder { await folder.workspace.discard() }
                    // Typing a follow-up while a reply streams must never lose the new draft.
                    if !partial.isEmpty || !draft.isEmpty || !actions.isEmpty {
                        turns.append(Turn(question: question, answer: partial, complete: false, actions: actions))
                    }
                    if draft.isEmpty { draft = question }
                }
                if stopped {
                    if start == .downloading {
                        let client = await host.client()
                        if let latest = await Task(operation: { try? await client.localStatus() }).value {
                            status = latest
                        }
                        feedback = isReady ? "Test stopped. Choose Test offline to try again."
                            : "Setup stopped. Vapor keeps files it finished checking."
                    } else {
                        feedback = "Stopped."
                    }
                    return
                }
                if let issue = error as? LocalCodingError {
                    feedback = issue.errorDescription
                    return
                }
                if start == .opening || start == .editing {
                    feedback = "Vapor couldn’t access the folder. Check its location and permissions."
                    return
                }
                tested = false
                let failed = activity
                status = try? await host.client().localStatus()
                if failed == .testing, isReady, (error as? AgentError) == .invalidResponse {
                    feedback = "The model is installed, but the test got no usable reply. Choose Test offline to try again."
                } else if (error as? AgentError) == .invalidRequest {
                    feedback = "This message is too long. Shorten it and try again."
                } else if (error as? AgentError) == .insufficientMemory, status?.state == .insufficientMemory,
                          folder?.composing != true, folder?.showsReview != true, folder?.removal == nil {
                    // The setup panel already explains memory pressure and offers Check again.
                    feedback = nil
                } else if question != nil, folder != nil, (error as? AgentError) == .invalidResponse {
                    feedback = "Vapor couldn’t use that reply. Name a source file or paste the failure here. Offline chat can’t run commands."
                } else if let issue = error as? AgentError {
                    feedback = issue.errorDescription
                } else if failed == .downloading {
                    feedback = error is URLError
                        ? "Download interrupted. Reconnect and try again. Vapor reuses files it finished checking."
                        : "Vapor couldn’t save and verify the model. Check free space and try again."
                } else {
                    feedback = "Vapor couldn’t check the model. Try again on this Mac."
                }
            }
        }
    }
}

private extension OnDeviceHost {
    /// Make a local-only request off the main actor. Omit an old question and reply
    /// together when the conversation exceeds the model’s input budget.
    func preview(question: String, turns: [OnDeviceChat.Turn]) throws -> (AgentClient, AgentPreview, Bool) {
        guard question.utf8.count <= 65_536 else { throw AgentError.invalidRequest }
        let client = client()
        let completed = turns.filter(\.complete)
        var prior = completed.suffix(12)
        while true {
            try Task.checkCancellation()
            var messages = [["role": "system", "content":
                "Answer the latest question directly. This chat runs offline on a Mac. You can only see text in the chat. " +
                "You cannot run commands or tests. Never report an execution or exit code as your own."]]
            for turn in prior {
                messages.append(["role": "user", "content": turn.question])
                messages.append(["role": "assistant", "content": turn.answer])
            }
            messages.append(["role": "user", "content": question])
            let body = try JSONSerialization.data(withJSONObject: ["messages": messages])
            do {
                return (client, try client.preview(body, using: .local), prior.count < completed.count)
            } catch AgentError.invalidRequest where !prior.isEmpty {
                prior = prior.dropFirst()
            }
        }
    }
}
