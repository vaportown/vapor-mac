// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

/// Only a visible Forum detail in the standalone window supplies its Back action.
/// Other workspace pages, including an extension opened by link, supply no action.
package struct VaporForumBack: PreferenceKey, Equatable {
    package static let defaultValue: Self? = nil
    package static func reduce(value: inout Self?, nextValue: () -> Self?) { value = nextValue() ?? value }
    package static func == (lhs: Self, rhs: Self) -> Bool { lhs.visit == rhs.visit }

    fileprivate let visit: UUID
    fileprivate let thread: Binding<String?>
    fileprivate let question: Binding<String?>

    @MainActor package func perform() {
        thread.wrappedValue = nil
        question.wrappedValue = nil
    }
}

// MARK: - Shared Native `Forum` Workspace Page (macOS Regular/Compact + iOS)

private extension EnvironmentValues {
    @Entry var measuringForumIndex = false
}

#if os(iOS)
extension EnvironmentValues {
    @Entry var savedForumFilter = ""
}
#endif

struct ForumIndexRow: ViewModifier {
    @Environment(\.measuringForumIndex) private var measuring
    let row: VaporViewNode

    private var action: String? {
        switch row {
        case .threadView(let thread, _, _, _): "forum.thread." + thread.id
        case .statusBanner(_, _, _, _, let id) where id?.hasPrefix("forum.question.") == true: id
        default: nil
        }
    }

    func body(content: Content) -> some View {
        if measuring, let action {
            content.vaporListRow(action)
        } else { content }
    }
}

/// Renders the `@vapor/forum` workspace tab via `VaporSmoothScrollView` and `VaporSlotRenderer`.
public struct VaporForumWorkspaceView: View {
    public let snapshot: ForumSnapshot
    @Binding public var selectedThreadId: String?
    @Binding public var filter: String
    public var onAnswerQuestion: (@MainActor (ForumQuestion, String, Bool) async -> Bool)?
    public var onPostReply: (@MainActor (ForumThread, String) async -> Bool)?

    @State private var visit = UUID()
    private var usesWindowBack = false
    private var back: VaporForumBack {
        VaporForumBack(visit: visit, thread: $selectedThreadId, question: selectedQuestion ?? $localQuestionId)
    }

    package func windowNavigation() -> Self {
        var copy = self
        copy.usesWindowBack = true
        return copy
    }

    private let postActions: (@MainActor (ForumPost) -> AnyView)?
    private let lastReply: ForumReplyReceipt?
    private let readState: ForumReadState
    private let updateFailed: Bool
    private let onRetry: (@MainActor () async -> Void)?
    private let client: VaporClient?
    private let threadClient: VaporClient?
    private let hostId: String?
    @Environment(\.forumImagePreview) private var imagePreview
    @Binding private var handoff: WorkspacePageHandoff?
    private var mode: RelayConnectionMode? { client?.mode }
    private struct IndexScope: Hashable {
        let mode: RelayConnectionMode?
        let reader: RelayConnectionMode?
        let host: Data?
        let page: InstalledWorkspacePage
        let device: Bool
        let query: Data
    }
    private struct ProjectionInput: Equatable, Sendable {
        let mode: RelayConnectionMode?
        let snapshot: ForumSnapshot
        let page: InstalledWorkspacePage
        let origin: WorkspacePageCatalog.Origin
        let hostId: String?
        let filter: String
        let canAnswer: Bool
    }
    private struct ReaderID: Hashable {
        let mode: RelayConnectionMode?
        let host: String?
        let project: Data
        let thread: String
    }

    private let suppliedDrafts: ForumDrafts?
    @State private var localDrafts = ForumDrafts()
    private var drafts: ForumDrafts { suppliedDrafts ?? localDrafts }
    @State private var localQuestionId: String?
    @State private var expandedProject: ForumDrafts.Destination?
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
    @State private var scrollController = VaporScrollController()
    #if os(iOS)
    private enum Field { case search }
    @FocusState private var focus: Field?
    #endif

    public init(
        snapshot: ForumSnapshot,
        selectedThreadId: Binding<String?>,
        filter: Binding<String>,
        drafts: ForumDrafts? = nil,
        selectedQuestion: Binding<String?>? = nil,
        client: VaporClient? = nil,
        threadClient: VaporClient? = nil,
        hostId: String? = nil,
        handoff: Binding<WorkspacePageHandoff?> = .constant(nil),
        lastReply: ForumReplyReceipt? = nil,
        readState: ForumReadState = .ready,
        updateFailed: Bool = false,
        onRetry: (@MainActor () async -> Void)? = nil,
        onAnswerQuestion: (@MainActor (ForumQuestion, String, Bool) async -> Bool)? = nil,
        onPostReply: (@MainActor (ForumThread, String) async -> Bool)? = nil,
        postActions: (@MainActor (ForumPost) -> AnyView)? = nil
    ) {
        self.client = client
        self.threadClient = threadClient ?? client
        self.hostId = hostId
        self._handoff = handoff
        self.snapshot = snapshot
        self._selectedThreadId = selectedThreadId
        self._filter = filter
        self.suppliedDrafts = drafts
        self.selectedQuestion = selectedQuestion
        self.onAnswerQuestion = onAnswerQuestion
        self.postActions = postActions
        self.lastReply = lastReply
        self.readState = readState
        self.updateFailed = updateFailed
        self.onRetry = onRetry
        self.onPostReply = onPostReply
    }

    public var body: some View {
        VaporWorkspacePages(client: client, hostId: hostId, handoff: $handoff) { page, origin in
            if readState == .ready || page.isPersonalForum {
                forumContent(page: page, origin: origin)
            } else {
                readStatus
            }
        }
    }

    // spec[impl ui.empty.next-action]
    private var readStatus: some View {
        VaporSmoothScrollView {
            VStack(alignment: .leading, spacing: 8) {
                switch readState {
                case .loading:
                    ProgressView("Loading Forum").controlSize(.small)
                case .chooseMac:
                    #if os(iOS)
                    Text("Choose a computer in Sessions to read its discussions.").font(VaporFont.reading(13))
                    #else
                    Text("Open Vapor in the menu bar and choose a Mac to read its discussions.").font(VaporFont.reading(13))
                    #endif
                case .disconnected:
                    Text("Reconnect to your computer to load Forum.").font(VaporFont.reading(13))
                case .restricted:
                    Text("Check Cloud Relay access in Settings to read Forum.").font(VaporFont.reading(13))
                case .failed(let reason):
                    Text("Couldn’t load Forum").font(VaporFont.bold(13))
                    Text(verbatim: reason).font(VaporFont.reading(13)).foregroundStyle(VaporTheme.inkMuted)
                    if let onRetry {
                        Button("Retry") { Task { await onRetry() } }
                            .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                            .accessibilityIdentifier("vapor.forum.retry")
                    }
                case .ready:
                    EmptyView()
                }
            }
            .font(VaporFont.regular(13))
            .foregroundStyle(VaporTheme.ink)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .vaporPageMargin()
            .padding(.vertical, 14)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("vapor.forum.readStatus")
        }
    }

    private func forumContent(page: InstalledWorkspacePage, origin: WorkspacePageCatalog.Origin) -> some View {
        let question = selectedQuestionId.flatMap { id -> ForumQuestion? in
            let matches = snapshot.questions.filter { SessionIdentity.same($0.id, id) }
            return matches.count == 1 ? matches.first : nil
        }
        let thread = selectedThreadId.flatMap { id -> ForumThread? in
            let matches = snapshot.threads.filter { SessionIdentity.same($0.id, id) }
            return matches.count == 1 ? matches.first : nil
        }
        let reading = question != nil || thread != nil
        let searchable = !page.isPersonalForum || mode == nil
        let query = searchable ? filter : ""
        // The stock index always projects this snapshot. Only a personal
        // extension changes renderers when the local catalog wakes up.
        let source: WorkspacePageCatalog.Origin = page.isPersonalForum ? origin : .device
        let scope = IndexScope(mode: mode, reader: threadClient?.mode, host: hostId.map { Data($0.utf8) },
                               page: page, device: source == .device, query: Data(query.utf8))
        let input = reading ? nil : ProjectionInput(mode: mode, snapshot: snapshot, page: page, origin: source,
                                                    hostId: hostId, filter: query, canAnswer: onAnswerQuestion != nil)
        return VStack(spacing: 0) {
            if updateFailed, let onRetry {
                HStack {
                    Text("Couldn’t update Forum. Showing the last posts.")
                        .font(VaporFont.reading(12)).foregroundStyle(VaporTheme.warn)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Retry") { Task { await onRetry() } }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                        .accessibilityIdentifier("vapor.forum.retry")
                }
                .padding(.horizontal, 16).padding(.vertical, 6)
            }
            if reading ? !usesWindowBack : searchable {
                headerBar(reading: reading)
                VaporHairline(subtle: true)
            }

            ForumViewport(input: input, client: client, onAction: handleNodeAction) { matches in
                Self.document(controller: scrollController) {
                    if let question { questionCard(question) }
                    else if let thread { threadDetail(thread, matches: matches) }
                }
            }
            .id(scope)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            #if os(iOS)
            if !reading, focus == .search { VaporFormKeyboard { focus = nil } }
            #endif
        }
        .preference(key: VaporForumBack.self, value: usesWindowBack && reading && handoff == nil ? back : nil)
        .background(VaporTheme.panelBg)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.forum.workspace")
        .onChange(of: selectedThreadId) { _, next in
            expandedProject = nil
            if next != nil { scrollController.scrollToTop(animated: false) }
        }
        .onChange(of: selectedQuestionId) { _, next in
            if next != nil { scrollController.scrollToTop(animated: false) }
        }
    }

    private static func document<Content: View>(controller: VaporScrollController, position: VaporListPosition? = nil,
                                                 @ViewBuilder content: @escaping () -> Content) -> some View {
        VaporSmoothScrollView(controller: controller, initialOffsetY: position?.controller.verticalOffset ?? 0) {
            VStack(alignment: .leading, spacing: 14, content: content)
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 24)
                .frame(maxWidth: 720, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .vaporListDocument(position)
        }
    }

    // Keep the index controller and projection while reading. Mount the
    // native clip only when the refreshed list has content to measure.
    private struct ForumViewport<Detail: View>: View {
        let input: ProjectionInput?
        let client: VaporClient?
        let onAction: @MainActor (String) -> Void
        @ViewBuilder let detail: (SavedForumMatches?) -> Detail
        @State private var position = VaporListPosition()
        @State private var projection: (ProjectionInput, VaporViewNode)?
        @State private var matches: SavedForumMatches?

        var body: some View {
            VStack(spacing: 0) {
                if let input {
                    if let projection, projection.0 == input {
                        list(projection.1, input: input)
                    } else if input.mode == nil {
                        list(VaporAppCoreBridge.shared.projectForumPage(
                            snapshot: input.snapshot, filter: input.filter, canAnswer: input.canAnswer), input: input)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                } else {
                    detail(matches)
                }
            }
            .onChange(of: input != nil) { _, listing in
                if listing { matches = nil }
            }
            .task(id: input) {
                if let input, let client { await project(input, client: client) }
            }
        }

        private func list(_ node: VaporViewNode, input: ProjectionInput) -> some View {
            VaporForumWorkspaceView.document(controller: position.controller, position: position) {
                VaporSlotRenderer(node: node, onAction: { id in
                    position.remember(id)
                    #if os(iOS)
                    if !input.page.isPersonalForum, id.hasPrefix("forum.thread.") {
                        let thread = String(id.dropFirst("forum.thread.".count))
                        matches = input.snapshot.savedMatches(threadID: thread, filter: input.filter)
                    }
                    #endif
                    onAction(id)
                })
                .environment(\.measuringForumIndex, true)
                #if os(iOS)
                .environment(\.savedForumFilter, input.page.isPersonalForum ? "" : input.filter)
                #endif
            }
        }

        private func project(_ input: ProjectionInput, client: VaporClient) async {
            let node: VaporViewNode
            if input.page.isPersonalForum {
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
                    VaporAppCoreBridge.shared.projectForumPage(snapshot: input.snapshot, filter: input.filter,
                                                                canAnswer: input.canAnswer)
                }.value
            }
            if !Task.isCancelled { projection = (input, node) }
        }
    }

    private func headerBar(reading: Bool) -> some View {
        HStack(spacing: 8) {
            if reading {
                FieldPageButton(action: back.perform) {
                    HStack(spacing: 4) {
                        VaporGlyphIcon(glyph: .chevronLeft, size: 12)
                        Text("Threads")
                            .font(VaporFont.regular(11.5))
                    }
                }
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                .accessibilityIdentifier("vapor.forum.back")
                Spacer()
            } else {
                searchField
                let openCount = snapshot.unansweredOwnerQuestions.count
                if openCount > 0 {
                    VaporMonoChip(text: "Needs you · \(openCount)", tint: VaporTheme.warn)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            VaporGlyphIcon(glyph: .search, size: 12)
                .foregroundStyle(VaporTheme.inkSubtle)
            TextField("Search Forum", text: $filter)
                #if os(iOS)
                .font(VaporFont.regular(16))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit { focus = nil }
                .vaporFormField(Field.search, focus: $focus, inset: 0, radius: 6.5)
                #else
                .textFieldStyle(.plain)
                .font(VaporFont.regular(12))
                #endif
                .foregroundStyle(VaporTheme.ink)
                .accessibilityIdentifier("vapor.forum.search")
            if !filter.isEmpty {
                Button {
                    filter = ""
                } label: {
                    VaporGlyphIcon(glyph: .close, size: 11)
                        .foregroundStyle(VaporTheme.inkMuted)
                        #if os(iOS)
                        .frame(width: 44, height: 44)
                        #else
                        .frame(width: 28, height: 28)
                        #endif
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear Forum search")
                .accessibilityIdentifier("vapor.forum.clear")
            }
        }
        .padding(.horizontal, 9)
        #if os(iOS)
        .frame(minHeight: 44)
        #else
        .frame(minHeight: 28)
        #endif
        .background(
            RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                .fill(VaporTheme.fieldBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                .strokeBorder(VaporTheme.ruleSubtle, lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private func threadDetail(_ thread: ForumThread, matches: SavedForumMatches?) -> some View {
        let questions = snapshot.questions
            .filter { $0.project.utf8.elementsEqual(thread.project.utf8) }
            .sorted { $0.createdAt < $1.createdAt }
        let decisions = snapshot.decisions
            .filter { $0.project.utf8.elementsEqual(thread.project.utf8) && $0.status == .kept }

        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                VaporMonoChip(text: thread.project, tint: VaporTheme.accent)
                VaporMonoChip(text: thread.status)
                Text("by \(thread.authorLabel)")
                    .font(VaporFont.regular(11))
                    .foregroundStyle(VaporTheme.inkMuted)
            }

            // spec[impl markdown.rich.shared]
            VaporMarkdown(thread.title, size: 15, isTitle: true).accessibilityAddTraits(.isHeader)

            let target = ForumDrafts.Destination(.reply, project: thread.project, id: thread.id)
            ForumThreadReader(thread: thread, snapshot: snapshot, client: threadClient, hostId: hostId,
                              scroll: scrollController, postActions: postActions,
                              lastReply: drafts.confirmedReply == target ? lastReply : nil, matches: matches)
                // The document has its own hosting controller. Carry the current visit's
                // image action across that boundary only for the saved thread.
                .environment(\.forumImagePreview, imagePreview)
                .id(ReaderID(mode: threadClient?.mode, host: hostId, project: Data(thread.project.utf8), thread: thread.id))

            if let onPostReply {
                ForumComposer(target: target, drafts: drafts, current: !updateFailed) { body in
                    await onPostReply(thread, body.text)
                }
                .id(target)
            }

            if !questions.isEmpty || !decisions.isEmpty {
                let expanded = expandedProject == target
                Button {
                    expandedProject = expanded ? nil : target
                } label: {
                    HStack(spacing: 6) {
                        VaporGlyphIcon(glyph: expanded ? .chevronDown : .chevronRight, size: 12)
                        Text("Project activity · \(thread.project)")
                    }
                }
                .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                .accessibilityIdentifier("vapor.forum.projectContext")
                .buttonStyle(VaporActionButtonStyle(variant: .secondary))
                if expanded {
                    let kept = keptAnswers(questions, decisions)
                    ForEach(questions) { question in questionCard(question, kept: kept) }
                    let separate = decisions.filter { !kept.contains(Data($0.id.utf8)) }
                    if !separate.isEmpty {
                        VaporSectionHeader("Kept decisions", dotColor: VaporTheme.ok)
                        ForEach(separate) { decision in
                            VStack(alignment: .leading, spacing: 4) {
                                VaporMarkdown(decision.title, size: 13, isTitle: true).accessibilityAddTraits(.isHeader)
                                VaporMarkdown(decision.rationale)
                            }
                        }
                    }
                }
            }
        }
    }

    // spec[impl field.forum.discussions]
    // A saved decision can repeat the same question and answer. Keep both
    // versions when the link is ambiguous or the paired copies disagree.
    private func keptAnswers(_ questions: [ForumQuestion], _ decisions: [ForumDecision]) -> Set<Data> {
        let links = Dictionary(grouping: questions, by: { Data(($0.keptDecisionId ?? "").utf8) })
        let records = Dictionary(grouping: decisions, by: { Data($0.id.utf8) })
        return Set(records.compactMap { id, rows in
            guard !id.isEmpty, rows.count == 1, let decision = rows.first, decision.status == .kept,
                  let owners = links[id], owners.count == 1, let q = owners.first,
                  let answer = q.answer, !answer.isEmpty, let author = q.answeredBy, !author.isEmpty,
                  SessionIdentity.same(q.project, decision.project), SessionIdentity.same(q.question, decision.title),
                  SessionIdentity.same(answer, decision.rationale), SessionIdentity.same(author, decision.author)
            else { return nil }
            return id
        })
    }

    private func questionCard(_ q: ForumQuestion, kept: Set<Data>? = nil) -> some View {
        let target = ForumDrafts.Destination(.answer(Data(q.question.utf8)), project: q.project, id: q.id)
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let answered = q.answer?.isEmpty == false

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if !answered { VaporGlyphIcon(glyph: .warning, size: 12).foregroundStyle(VaporTheme.warn) }
                Text("Question · \(q.project)")
                    .font(VaporFont.regular(10))
                    .tracking(0.8)
                    .foregroundStyle(answered ? VaporTheme.inkMuted : VaporTheme.warn)
            }
            // spec[impl markdown.rich.shared]
            VaporMarkdown(q.question)

            if let answer = q.answer, !answer.isEmpty {
                HStack(spacing: 6) {
                    VaporGlyphIcon(glyph: .check, size: 11).foregroundStyle(VaporTheme.ok)
                    let saved = q.keptDecisionId.map {
                        (kept ?? keptAnswers(snapshot.questions, snapshot.decisions)).contains(Data($0.utf8))
                    } == true
                    Text(saved ? "Kept decision" : "Answered").font(VaporFont.bold(12)).foregroundStyle(VaporTheme.ok)
                }
                VaporMarkdown(answer)
                if drafts.sending != target, !drafts[target].text.isEmpty {
                    Text("Your unsent draft").font(VaporFont.bold(11))
                    VaporMarkdown(drafts[target].text, size: 13)
                }
            } else if let onAnswerQuestion {
                ForumComposer(target: target, drafts: drafts, current: !updateFailed) { body in
                    await onAnswerQuestion(q, body.text, body.keepDecision)
                }
                .id(target)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(shape.fill(answered ? VaporTheme.fieldBg : VaporTheme.warn.opacity(0.10)))
        .overlay(shape.strokeBorder(answered ? VaporTheme.ruleSubtle : VaporTheme.warn.opacity(0.32), lineWidth: 0.5))
    }

    private func handleNodeAction(_ actionId: String) {
        if actionId.hasPrefix("forum.thread.") {
            selectedQuestionId = nil
            selectedThreadId = String(actionId.dropFirst("forum.thread.".count))
        } else if actionId.hasPrefix("forum.question.") {
            let qid = String(actionId.dropFirst("forum.question.".count))
            if let q = snapshot.questions.first(where: { SessionIdentity.same($0.id, qid) }) {
                selectedThreadId = nil
                selectedQuestionId = q.id
            }
        }
    }
}

/// Each editor follows the record even when a thread is replaced in place.
/// spec[impl ui.action.primary]
private struct ForumComposer: View {
    let target: ForumDrafts.Destination
    let drafts: ForumDrafts
    let current: Bool
    let submit: @MainActor (ForumDrafts.Body) async -> Bool

    private var replying: Bool { target.kind == .reply }

    var body: some View {
        let draft = Binding(get: { drafts[target] }, set: { drafts[target] = $0 })
        let enabled = current && drafts.canSubmit(target)
        VStack(alignment: .leading, spacing: 8) {
            TextField(replying ? "Reply to thread" : "Your answer", text: draft.text, axis: .vertical)
                .lineLimit(1...7)
                .textFieldStyle(.plain)
                .font(VaporFont.code(13))
                .foregroundStyle(VaporTheme.ink)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(VaporTheme.rule, lineWidth: 0.5))
                .accessibilityIdentifier(replying ? "vapor.forum.reply" : "vapor.forum.answer")
            if drafts.unconfirmed.contains(target) {
                Text(replying ? "Check the thread before posting again. Vapor couldn’t confirm your reply."
                              : "Check the question before answering again. Vapor couldn’t confirm your answer.")
                    .font(VaporFont.reading(12))
                    .foregroundStyle(VaporTheme.warn)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                if !replying {
                    Toggle("Keep as project decision", isOn: draft.keepDecision)
                        .toggleStyle(VaporToggleStyle())
                        .font(VaporFont.regular(12))
                        .foregroundStyle(VaporTheme.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                if drafts.sending == target { ProgressView().controlSize(.small).accessibilityLabel("Sending") }
                Button(replying ? "Post reply" : "Answer") {
                    guard current, let submission = drafts.begin(target) else { return }
                    Task {
                        let confirmed = await submit(submission.body)
                        drafts.finish(submission, confirmed: confirmed)
                    }
                }
                .buttonStyle(VaporActionButtonStyle(variant: enabled && !drafts.unconfirmed.contains(target) ? .inverted : .secondary))
                .disabled(!enabled)
                .accessibilityIdentifier(replying ? "vapor.forum.post" : "vapor.forum.submitAnswer")
            }
        }
    }
}

/// Keep the authored source available alongside the native presentation.
struct ForumPostBody: View {
    let source: String
    var preview = false
    @Environment(\.forumImagePreview) private var imagePreview
    @State private var presentation: (source: String, node: VaporViewNode?)?
    @State private var showsSource = false

    var body: some View {
        if ForumInlinePanel.isCandidate(source) {
            Group {
                if preview {
                    Text(verbatim: panelSummary ?? "Open post")
                } else {
                    panelOrSource
                }
            }
            .task(id: Data(source.utf8)) {
                let result = await ForumPanelReader.shared.read(source)
                guard !Task.isCancelled else { return }
                showsSource = false
                presentation = (source, result)
            }
        } else if preview {
            VaporMarkdownPreview(source, size: 13)
        } else {
            // Host previews can contain fragments. Only saved posts reach this view.
            // spec[impl markdown.core.one]
            VaporMarkdown.savedPost(source, image: imagePreview)
                .font(VaporFont.reading(13))
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("vapor.forum.markdown")
        }
    }

    // A thread can open a panel, but its row is one button. Describe the first
    // card without exposing the wire data or mounting controls inside the row.
    private var panelSummary: String? {
        guard let presentation, SessionIdentity.same(presentation.source, source),
              var node = presentation.node else { return nil }
        while case let .stack(_, _, children) = node, let first = children.first { node = first }
        guard case let .keyValueCard(title, rows) = node else { return nil }
        let pairs = rows.prefix(2).map { $0.label + " " + $0.value }
        return ([title].compactMap { $0 } + pairs).joined(separator: " · ")
    }

    private var panelOrSource: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let presentation, SessionIdentity.same(presentation.source, source) {
                if let node = presentation.node {
                    if showsSource {
                        panelSource
                    } else {
                        VaporSlotRenderer(node: node)
                            .accessibilityElement(children: .contain)
                            .accessibilityIdentifier("vapor.forum.inlinePanel")
                    }
                    Button(showsSource ? "Show panel" : "Show source") { showsSource.toggle() }
                        .buttonStyle(VaporActionButtonStyle())
                        .accessibilityIdentifier("vapor.forum.inlinePanel.source")
                } else {
                    Text("Vapor can’t display this panel. Here’s the original post.")
                        .font(VaporFont.reading(13)).foregroundStyle(VaporTheme.inkMuted)
                        .accessibilityIdentifier("vapor.forum.inlinePanel.unavailable")
                    panelSource
                }
            } else {
                // Never flash the wire data or a previous card while parsing.
                Text("Opening panel…").font(VaporFont.reading(13)).foregroundStyle(VaporTheme.inkMuted)
            }
        }
    }

    private var panelSource: some View {
        sourceText(font: VaporFont.code(12))
            .accessibilityIdentifier("vapor.forum.inlinePanel.json")
    }

    private func sourceText(font: Font) -> some View {
        Text(verbatim: source)
            .font(font)
            .foregroundStyle(VaporTheme.ink.opacity(0.92))
            .lineSpacing(3)
            .textSelection(.enabled)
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
