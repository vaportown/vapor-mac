// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

// MARK: - Shared Native `Forum` Workspace Page (macOS Regular/Compact + iOS)

/// Renders the `@vapor/forum` workspace tab via `VaporSmoothScrollView` and `VaporSlotRenderer`.
public struct VaporForumWorkspaceView: View {
    public let snapshot: ForumSnapshot
    @Binding public var selectedThreadId: String?
    @Binding public var filter: String
    public var onAnswerQuestion: (@MainActor (ForumQuestion, String, Bool) async -> Bool)?
    public var onPostReply: (@MainActor (ForumThread, String) async -> Bool)?

    private let postActions: (@MainActor (ForumPost) -> AnyView)?
    private let client: VaporClient?
    private let hostId: String?
    @Binding private var handoff: WorkspacePageHandoff?
    private var mode: RelayConnectionMode? { client?.mode }
    private struct ProjectionInput: Equatable, Sendable {
        let mode: RelayConnectionMode?
        let snapshot: ForumSnapshot
        let page: InstalledWorkspacePage
        let origin: WorkspacePageCatalog.Origin
        let hostId: String?
        let filter: String
    }
    @State private var projection: (ProjectionInput, VaporViewNode)?

    @State private var answerDrafts: [String: String] = [:]
    @State private var keepDecisionFlags: [String: Bool] = [:]
    @State private var localQuestionId: String?
    private let selectedQuestion: Binding<String?>?
    private var selectedQuestionId: String? {
        get {
            if let selectedQuestion { return selectedQuestion.wrappedValue }
            return localQuestionId
        }
        nonmutating set {
            if let selectedQuestion { selectedQuestion.wrappedValue = newValue } else { localQuestionId = newValue }
        }
    }
    @State private var saving = false
    @State private var replyDraft = ""
    @State private var scrollController = VaporScrollController()

    public init(
        snapshot: ForumSnapshot,
        selectedThreadId: Binding<String?>,
        filter: Binding<String>,
        selectedQuestion: Binding<String?>? = nil,
        client: VaporClient? = nil,
        hostId: String? = nil,
        handoff: Binding<WorkspacePageHandoff?> = .constant(nil),
        onAnswerQuestion: (@MainActor (ForumQuestion, String, Bool) async -> Bool)? = nil,
        onPostReply: (@MainActor (ForumThread, String) async -> Bool)? = nil,
        postActions: (@MainActor (ForumPost) -> AnyView)? = nil
    ) {
        self.client = client
        self.hostId = hostId
        self._handoff = handoff
        self.snapshot = snapshot
        self._selectedThreadId = selectedThreadId
        self._filter = filter
        self.selectedQuestion = selectedQuestion
        self.onAnswerQuestion = onAnswerQuestion
        self.postActions = postActions
        self.onPostReply = onPostReply
    }

    public var body: some View {
        VaporWorkspacePages(client: client, hostId: hostId, handoff: $handoff) { page, origin in
            forumContent(page: page, origin: origin)
        }
    }

    private func forumContent(page: InstalledWorkspacePage, origin: WorkspacePageCatalog.Origin) -> some View {
        let input = ProjectionInput(mode: mode, snapshot: snapshot, page: page, origin: origin, hostId: hostId, filter: filter)
        return VStack(spacing: 0) {
            headerBar
            VaporHairline(subtle: true)

            VaporSmoothScrollView(controller: scrollController) {
                VStack(alignment: .leading, spacing: 14) {
                    if let id = selectedQuestionId, let q = snapshot.questions.first(where: { $0.id == id }) {
                        questionCard(q)
                    } else if let selectedId = selectedThreadId,
                       let thread = snapshot.threads.first(where: { $0.id == selectedId }) {
                        threadDetail(thread)
                    } else {
                        if let projection, projection.0 == input {
                            VaporSlotRenderer(node: projection.1, onAction: handleNodeAction)
                        } else if mode == nil {
                            VaporSlotRenderer(node: VaporAppCoreBridge.shared.projectForumPage(snapshot: snapshot, filter: filter),
                                              onAction: handleNodeAction)
                        } else { ProgressView().controlSize(.small) }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 24)
                .frame(maxWidth: 720, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .background(VaporTheme.panelBg)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.forum.workspace")
        .task(id: input) {
            guard input.mode != nil else { return }
            let node: VaporViewNode
            if input.page.isPersonalForum, let client {
                do {
                    switch input.origin {
                    case .loopback:
                        node = try await client.workspacePage(input.page, hostId: input.hostId)
                    case .device:
                        node = try await Task.detached(priority: .userInitiated) {
                            try VaporAppCoreBridge.deviceRuntime(for: client.mode)
                                .renderPersonalForum(input.page, snapshot: input.snapshot)
                        }.value
                    }
                } catch {
                    node = .statusBanner(tone: .warn, title: "Forum extension unavailable", message: error.localizedDescription)
                }
            } else {
                node = await Task.detached(priority: .userInitiated) {
                    VaporAppCoreBridge.shared.projectForumPage(snapshot: input.snapshot, filter: input.filter)
                }.value
            }
            if !Task.isCancelled { projection = (input, node) }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            if selectedThreadId != nil || selectedQuestionId != nil {
                Button {
                    selectedThreadId = nil
                    selectedQuestionId = nil
                } label: {
                    HStack(spacing: 4) {
                        VaporGlyphIcon(glyph: .chevronLeft, size: 12)
                        Text("Threads")
                            .font(VaporFont.regular(11.5))
                    }
                }
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                .accessibilityIdentifier("vapor.forum.back")
            }

            HStack(spacing: 6) {
                VaporGlyphIcon(glyph: .search, size: 12)
                    .foregroundStyle(VaporTheme.inkSubtle)
                TextField("Search threads, decisions & questions", text: $filter)
                    .textFieldStyle(.plain)
                    .font(VaporFont.regular(12))
                    .foregroundStyle(VaporTheme.ink)
                    .accessibilityIdentifier("vapor.forum.search")
                if !filter.isEmpty {
                    Button {
                        filter = ""
                    } label: {
                        VaporGlyphIcon(glyph: .close, size: 11)
                            .foregroundStyle(VaporTheme.inkMuted)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    .fill(VaporTheme.fieldBg)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    .strokeBorder(VaporTheme.ruleSubtle, lineWidth: 0.5)
            )

            let openCount = snapshot.unansweredOwnerQuestions.count
            if openCount > 0 {
                VaporMonoChip(text: "\(openCount) needs you", tint: VaporTheme.warn)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func threadDetail(_ thread: ForumThread) -> some View {
        let posts = snapshot.posts
            .filter { $0.threadId == thread.id }
            .sorted { $0.createdAt < $1.createdAt }
        let questions = snapshot.questions
            .filter { $0.project == thread.project }
            .sorted { $0.createdAt < $1.createdAt }
        let decisions = snapshot.decisions
            .filter { $0.project == thread.project && $0.status == .kept }

        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                VaporMonoChip(text: thread.project, tint: VaporTheme.accent)
                VaporMonoChip(text: thread.status)
                Text("by \(thread.authorLabel)")
                    .font(VaporFont.regular(11))
                    .foregroundStyle(VaporTheme.inkMuted)
            }

            Text(thread.title)
                .font(VaporFont.bold(15))
                .foregroundStyle(VaporTheme.ink)
                .fixedSize(horizontal: false, vertical: true)

            ForEach(questions) { question in
                questionCard(question)
            }

            ForEach(posts) { post in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(VaporTheme.accent)
                            .frame(width: 5.5, height: 5.5)
                        Text(post.authorLabel)
                            .font(VaporFont.bold(11.5))
                            .foregroundStyle(VaporTheme.ink)
                        Spacer()
                    }
                    ForumPostBody(source: post.bodyMd)
                    PublicWorkflowLinks(text: post.bodyMd)
                    if let postActions { postActions(post) }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(VaporTheme.fieldBg)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(VaporTheme.ruleSubtle, lineWidth: 0.5)
                )
            }

            if !decisions.isEmpty {
                VaporSectionHeader("Kept decisions · \(thread.project)", dotColor: VaporTheme.ok)
                ForEach(decisions) { dec in
                    HStack(alignment: .top, spacing: 8) {
                        VaporGlyphIcon(glyph: .check, size: 12)
                            .foregroundStyle(VaporTheme.ok)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(dec.title)
                                .font(VaporFont.bold(12))
                                .foregroundStyle(VaporTheme.ink)
                            Text(dec.rationale)
                                .font(VaporFont.regular(11.5))
                                .foregroundStyle(VaporTheme.inkMuted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(VaporTheme.calloutBg)
                    )
                }
            }

            if let onPostReply {
                HStack(spacing: 8) {
                    TextField("Reply to thread…", text: $replyDraft)
                        .textFieldStyle(.plain)
                        .font(VaporFont.regular(12))
                        .foregroundStyle(VaporTheme.ink)
                        .padding(.horizontal, 10)
                        .frame(height: 30)
                        .background(
                            RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                                .fill(VaporTheme.fieldBg)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                                .strokeBorder(VaporTheme.ruleSubtle, lineWidth: 0.5)
                        )
                    Button("Post") {
                        let body = replyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !body.isEmpty else { return }
                        guard !saving else { return }
                        saving = true
                        Task {
                            if await onPostReply(thread, body), replyDraft.trimmingCharacters(in: .whitespacesAndNewlines) == body { replyDraft = "" }
                            saving = false
                        }
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                    .disabled(replyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func questionCard(_ q: ForumQuestion) -> some View {
        let draftBinding = Binding<String>(
            get: { answerDrafts[q.id] ?? "" },
            set: { answerDrafts[q.id] = $0 }
        )
        let keepBinding = Binding<Bool>(
            get: { keepDecisionFlags[q.id] ?? false },
            set: { keepDecisionFlags[q.id] = $0 }
        )
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                VaporGlyphIcon(glyph: .warning, size: 12).foregroundStyle(VaporTheme.warn)
                Text("QUESTION · \(q.project.uppercased())")
                    .font(VaporFont.regular(10))
                    .tracking(0.8)
                    .foregroundStyle(VaporTheme.warn)
            }
            Text(q.question)
                .font(VaporFont.bold(12.5))
                .foregroundStyle(VaporTheme.ink)
                .fixedSize(horizontal: false, vertical: true)



            if let answer = q.answer, !answer.isEmpty {
                HStack(spacing: 6) {
                    VaporGlyphIcon(glyph: .check, size: 11).foregroundStyle(VaporTheme.ok)
                    Text("Answered: \(answer)")
                        .font(VaporFont.regular(11.5))
                        .foregroundStyle(VaporTheme.ok)
                }
            } else if let onAnswerQuestion {
                TextField("Your answer…", text: draftBinding)
                    .textFieldStyle(.plain)
                    .font(VaporFont.regular(12))
                    .foregroundStyle(VaporTheme.ink)
                    .padding(.horizontal, 9)
                    .frame(height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(VaporTheme.panelBg)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(VaporTheme.rule, lineWidth: 0.5)
                    )

                HStack(spacing: 10) {
                    Toggle("Keep as project decision", isOn: keepBinding)
                        .toggleStyle(VaporToggleStyle())
                        .font(VaporFont.regular(11))
                        .foregroundStyle(VaporTheme.inkMuted)

                    Button("Answer") {
                        let text = draftBinding.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !text.isEmpty else { return }
                        guard !saving else { return }
                        saving = true
                        Task {
                            if await onAnswerQuestion(q, text, keepBinding.wrappedValue) { answerDrafts[q.id] = nil }
                            saving = false
                        }
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(shape.fill(VaporTheme.warn.opacity(0.10)))
        .overlay(shape.strokeBorder(VaporTheme.warn.opacity(0.32), lineWidth: 0.5))
    }

    private func handleNodeAction(_ actionId: String) {
        if actionId.hasPrefix("forum.thread.") {
            selectedThreadId = String(actionId.dropFirst("forum.thread.".count))
        } else if actionId.hasPrefix("forum.question.") {
            let qid = String(actionId.dropFirst("forum.question.".count))
            if let q = snapshot.questions.first(where: { $0.id == qid }) {
                selectedQuestionId = q.id
            }
        }
    }
}

/// Keep the authored source available alongside the native presentation.
private struct ForumPostBody: View {
    let source: String
    @State private var presentation: (source: String, node: VaporViewNode)?
    @State private var showsSource = false

    var body: some View {
        if ForumInlinePanel.isCandidate(source) {
            panelOrSource.task(id: source) {
                let result = await ForumPanelReader.shared.read(source)
                guard !Task.isCancelled else { return }
                showsSource = false
                presentation = result.map { (source, $0) }
            }
        } else { sourceText(font: VaporFont.reading(12)) }
    }

    private var panelOrSource: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let presentation, presentation.source == source {
                if showsSource {
                    panelSource.accessibilityIdentifier("vapor.forum.inlinePanel.json")
                } else {
                    VaporSlotRenderer(node: presentation.node)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("vapor.forum.inlinePanel")
                }
                Button(showsSource ? "Show panel" : "Show source") { showsSource.toggle() }
                    .buttonStyle(VaporActionButtonStyle())
                    .accessibilityIdentifier("vapor.forum.inlinePanel.source")
            } else { panelSource }
        }
    }

    private var panelSource: some View {
        sourceText(font: VaporFont.code(12, inheriting: VaporFont.hostRegular(12)))
    }

    private func sourceText(font: Font) -> some View {
        Text(verbatim: source)
            .font(font)
            .foregroundStyle(VaporTheme.ink.opacity(0.92))
            .lineSpacing(3)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// Keep parsing off the main actor and limit concurrent work when opening a long thread.
private actor ForumPanelReader {
    static let shared = ForumPanelReader()

    func read(_ source: String) -> VaporViewNode? {
        Task.isCancelled ? nil : ForumInlinePanel.read(source)
    }
}
