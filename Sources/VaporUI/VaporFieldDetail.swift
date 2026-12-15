// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

/// A fresh random marker per edit lets the window retire stale choices without
/// receiving any selected text, comments, or source coordinates.
public struct VaporFieldDrafts: PreferenceKey {
    public static let defaultValue = Set<UUID>()
    public static func reduce(value: inout Set<UUID>, nextValue: () -> Set<UUID>) {
        value.formUnion(nextValue())
    }
}

public extension EnvironmentValues {
    @Entry var vaporFieldWindowWidth: CGFloat = 0
}

private extension EnvironmentValues {
    @Entry var fieldDrafts = Set<UUID>()
}

/// Only navigation inside the Field uses this button. Leaving the whole record
/// belongs to the enclosing editor, including when both panes have unsent input.
struct FieldPageButton<Label: View>: View {
    @Environment(\.fieldDrafts) private var drafts
    #if os(macOS)
    @Environment(\.vaporQuoteRecovery) private var recovery
    #endif
    @State private var choice: Set<UUID>?
    let action: () -> Void
    let label: Label

    init(action: @escaping () -> Void, @ViewBuilder label: () -> Label) {
        self.action = action
        self.label = label()
    }

    init(_ title: String, action: @escaping () -> Void) where Label == Text {
        self.init(action: action) { Text(verbatim: title) }
    }

    var body: some View {
        Button {
            if drafts.isEmpty { action() } else { choice = drafts }
        } label: { label }
        .alert("Discard unsaved passages and comments?", isPresented: Binding(
            get: { choice != nil }, set: { if !$0 { choice = nil } }
        ), presenting: choice) { previous in
            Button("Keep editing", role: .cancel) {}
            Button("Discard edits", role: .destructive) {
                guard previous == drafts else { return }
                #if os(macOS)
                recovery?.discard()
                #endif
                action()
            }
        }
        .onChange(of: drafts) { _, _ in choice = nil }
    }
}

public struct VaporFieldVisible: PreferenceKey {
    public static let defaultValue = false
    public static func reduce(value: inout Bool, nextValue: () -> Bool) { value = nextValue() || value }
}

/// The Field owns its page and navigation while the reader moves between a column and sheet.
@MainActor @Observable
final class FieldForumReading {
    let subject: FieldSubject
    let mode: RelayConnectionMode?
    var expandedSheet = false
    var snapshot: ForumSnapshot?
    var failed = false
    var refresh = 0
    // spec[impl field.forum.discussions]
    // The two Forum bindings present a single detail, including after a refresh.
    private enum Detail { case thread(String), question(String) }
    private var detail: Detail?
    var thread: String? {
        get { if case .thread(let id) = detail { id } else { nil } }
        set { detail = newValue.map(Detail.thread) }
    }
    var question: String? {
        get { if case .question(let id) = detail { id } else { nil } }
        set { detail = newValue.map(Detail.question) }
    }
    var filter = ""
    var passagesFromSession = false
    #if os(macOS)
    var restoring: FieldQuoteRecovery.Visit?
    var record: FieldQuoteRecord?
    #endif

    init(_ subject: FieldSubject, mode: RelayConnectionMode?) {
        self.subject = subject
        self.mode = mode
    }

    func matches(_ record: FieldSubject?, mode: RelayConnectionMode?) -> Bool {
        guard let record, mode == self.mode, record.kind == subject.kind else { return false }
        return record.id.utf8.elementsEqual(subject.id.utf8)
            && record.project.utf8.elementsEqual(subject.project.utf8)
            && record.host.map { Data($0.utf8) } == subject.host.map { Data($0.utf8) }
    }
}

/// The record and its Field share one row of controls above both panes.
@MainActor
struct VaporRecordNavigation {
    var host: String?
    var backTitle = ""
    var back: (() -> Void)?
    var backDisabled = false
    var refresh: (() -> Void)?
    var refreshDisabled = false

    @ViewBuilder var controls: some View {
        if let back {
            Button(backTitle, action: back)
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                .disabled(backDisabled)
                .fixedSize()
        }
        if let host {
            Text(verbatim: host).font(VaporFont.regular(12)).foregroundStyle(VaporTheme.inkMuted)
                .lineLimit(1).truncationMode(.middle).layoutPriority(-1)
                .help(host)
        }
        Spacer(minLength: 0)
        if let refresh {
            Button(action: refresh) { VaporGlyphIcon(glyph: .refresh, size: 14) }
                #if os(iOS)
                .buttonStyle(VaporToolButtonStyle(side: 44))
                #else
                .buttonStyle(VaporToolButtonStyle())
                #endif
                .accessibilityLabel("Refresh")
                .help("Refresh")
                .disabled(refreshDisabled)
        }
    }
}

/// The person opens this read-only, project-filtered Forum on the selected record.
public struct VaporFieldDetail<Detail: View>: View {
    private struct Request: Equatable {
        let reading: ObjectIdentifier
        let refresh: Int
    }
    private let subject: FieldSubject?
    private let client: VaporClient?
    private let projects: [ProjectInfo]
    private let detail: Detail
    private var navigation: VaporRecordNavigation?
    private var header: ((AnyView) -> AnyView)?

    /// Put the Field action in the detail's header, including when no project is selected.
    public func recordHeader<Header: View>(@ViewBuilder _ make: @escaping (AnyView) -> Header) -> Self {
        var view = self
        view.header = { AnyView(make($0)) }
        return view
    }

    func recordNavigation(_ navigation: VaporRecordNavigation?) -> Self {
        var view = self
        view.navigation = navigation
        return view
    }
    @Environment(\.vaporFieldWindowWidth) private var width
    @State private var reading: FieldForumReading?
    @State private var drafts = Set<UUID>()
    #if os(macOS)
    @Environment(\.vaporQuoteRecovery) private var recovery
    @Environment(\.vaporFieldRecord) private var record
    @Environment(\.vaporFieldQuoteAccess) private var access
    #endif

    public init(subject: FieldSubject?, client: VaporClient?, projects: [ProjectInfo], @ViewBuilder detail: () -> Detail) {
        self.subject = subject
        self.client = client
        self.projects = projects
        self.detail = detail()
    }

    public var body: some View {
        #if os(macOS)
        let open = reading?.record == record && reading?.matches(subject, mode: client?.mode) == true
        #else
        let open = reading?.matches(subject, mode: client?.mode) == true
        #endif
        let allowed = open && client.map { subject?.permits($0.mode, projects: projects) == true } == true
        let request = allowed ? reading.map { Request(reading: ObjectIdentifier($0), refresh: $0.refresh) } : nil
        GeometryReader { geometry in
            let window = width == 0 ? geometry.size.width : width
            let beside = FieldPanelLayout.beside(window: window, detail: geometry.size.width)
            #if os(iOS)
            let compact = window < 620
            let needsSheet = FieldPanelLayout.needsCompactSheet(window: window, height: geometry.size.height)
            let sheet = compact && (needsSheet || reading?.expandedSheet == true)
            #else
            let sheet = false
            let compact = false
            #endif
            VStack(alignment: .leading, spacing: 0) {
                if let header {
                    header(AnyView(fieldToggle(open: open)))
                } else if navigation != nil || subject != nil {
                    HStack(spacing: 8) {
                        if let navigation { navigation.controls }
                        fieldToggle(open: open)
                    }
                    .vaporPageMargin()
                    .padding(.vertical, 4)
                }
                let layout = beside ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
                layout {
                    detail.frame(maxWidth: .infinity, maxHeight: .infinity)
                    if open && !sheet {
                        Rectangle().fill(VaporTheme.rule).frame(width: beside ? 1 : nil, height: beside ? nil : 1)
                        panel(allowed, expand: compact ? { reading?.expandedSheet = true } : nil)
                            .frame(width: beside ? (geometry.size.width - 1) / 2 : nil,
                                   height: beside ? nil : geometry.size.height * 0.4)
                    }
                }
            }
            #if os(iOS)
            .sheet(isPresented: Binding(get: { open && sheet }, set: { if !$0 && (needsSheet || reading?.expandedSheet == true) { reading = nil } })) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Button("Close Field") { reading = nil }.keyboardShortcut("j", modifiers: .command)
                        if !needsSheet {
                            Button("Show below detail") { reading?.expandedSheet = false }
                        }
                    }.buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true)).padding(.horizontal)
                    panel(allowed)
                }
                .padding(.top).presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
            }
            #endif
        }
        .environment(\.fieldDrafts, drafts)
        #if os(macOS)
        .transformPreference(VaporFieldDrafts.self) { markers in
            if open, let recovery { markers.formUnion(recovery.markers) }
        }
        .onChange(of: record, initial: true) { previous, current in
            if previous != current { reading = nil }
            guard let subject, let current, let recovery, !recovery.markers.isEmpty else { return }
            guard let client, client.mode.isLocalLoopback, subject.permits(client.mode, projects: projects) else {
                recovery.discard()
                return
            }
            guard let visit = recovery.begin(subject, record: current, access: access) else { return }
            let page = FieldForumReading(subject, mode: client.mode)
            page.record = current
            page.thread = visit.thread
            page.restoring = visit
            reading = page
        }
        .onChange(of: allowed) { _, allowed in
            if !allowed && open { recovery?.discard() }
        }
        #endif
        .onPreferenceChange(VaporFieldDrafts.self) { drafts = $0 }
        .preference(key: VaporFieldVisible.self, value: open)
        .onChange(of: open) { _, open in if !open { reading = nil } }
        .onChange(of: allowed) { _, allowed in if !allowed && open { reading = nil } }
        .task(id: request) {
            guard let request, let reading, ObjectIdentifier(reading) == request.reading, let client else { return }
            reading.failed = false
            do {
                let result = try await reading.subject.read(using: client, projects: projects)
                try Task.checkCancellation()
                #if os(macOS)
                if let visit = reading.restoring { recovery?.reconcile(visit, posts: result.posts) }
                #endif
                reading.snapshot = result
            } catch {
                guard !Task.isCancelled else { return }
                #if os(macOS)
                if let visit = reading.restoring { recovery?.failed(visit, error: error) }
                #endif
                reading.snapshot = nil
                reading.failed = true
            }
        }
    }

    @ViewBuilder private func fieldToggle(open: Bool) -> some View {
        if let subject {
            FieldPageButton(open ? "Hide Field" : "Show Field") {
                reading = open ? nil : FieldForumReading(subject, mode: client?.mode)
                #if os(macOS)
                reading?.record = record
                #endif
            }
            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
            .keyboardShortcut("j", modifiers: .command)
            .help(VaporShortcut.fieldPanel.labelling("Toggle Field"))
            .accessibilityIdentifier("vapor.field.toggle")
            .fixedSize()
        }
    }

    @ViewBuilder private func panel(_ allowed: Bool, expand: (() -> Void)? = nil) -> some View {
        if allowed, let reading {
            ProjectForumPanel(reading: reading, client: client, expand: expand).id(ObjectIdentifier(reading))
        } else {
            Text("Connect to the host with this registered project to read its Forum.")
                .font(VaporFont.regular(13)).padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}

private struct ProjectForumPanel: View {
    @Bindable var reading: FieldForumReading
    let client: VaporClient?
    let expand: (() -> Void)?
    #if os(macOS)
    @Environment(\.vaporFieldQuoteAccess) private var quoteAccess
    @Environment(\.vaporSavedFuelAccess) private var fuelAccess
    @State private var showFuel = false
    @State private var showPassages = false
    @State private var opened: SavedForumQuote?
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Forum").font(VaporFont.bold(13))
                Text(reading.subject.project).font(VaporFont.regular(12)).foregroundStyle(VaporTheme.inkMuted).lineLimit(1)
                Spacer()
                if let expand {
                    Button("Expand", action: expand)
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                }
                #if os(macOS)
                if let fuelAccess, reading.subject.host?.utf8.elementsEqual(fuelAccess.host.utf8) == true {
                    Button("Saved Fuel points") { showFuel = true }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                        .sheet(isPresented: $showFuel) {
                            SavedFuelPoints(access: fuelAccess, project: reading.subject.project)
                                .id([Data(fuelAccess.host.utf8), Data(reading.subject.project.utf8)])
                        }
                }
                if let quoteAccess, quoteAccess.matches(reading.subject), reading.snapshot != nil {
                    FieldPageButton(showPassages ? "Read Forum" : "Saved passages") { opened = nil; showPassages.toggle() }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                }
                #endif
                if reading.failed && reading.snapshot == nil {
                    Button("Retry") { reading.failed = false; reading.refresh += 1 }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                } else {
                    FieldPageButton("Refresh") { reading.snapshot = nil; reading.refresh += 1 }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                }
            }.padding(.horizontal, 12).padding(.vertical, 5)
            VaporHairline(subtle: true)
            if let snapshot = reading.snapshot {
                #if os(macOS)
                if let quoteAccess, quoteAccess.matches(reading.subject) {
                    if showPassages, let opened, let post = snapshot.posts.first(where: { $0.id == opened.selection.postId && $0.threadId == opened.selection.threadId }) {
                        FieldPassageContext(subject: reading.subject, post: post, quote: opened, access: quoteAccess,
                                            fromThisSession: reading.passagesFromSession,
                                            back: { self.opened = nil }, thread: {
                            reading.filter = ""
                            reading.thread = post.threadId
                            self.opened = nil
                            showPassages = false
                        }).modifier(FieldQuoteVisibility()).id(opened.id)
                    } else if showPassages {
                        FieldSavedPassages(subject: reading.subject, access: quoteAccess, snapshot: snapshot,
                                           fromSession: $reading.passagesFromSession,
                                           open: { opened = $0 }).modifier(FieldQuoteVisibility())
                    } else {
                        VaporForumWorkspaceView(snapshot: snapshot, selectedThreadId: $reading.thread, filter: $reading.filter,
                                                selectedQuestion: $reading.question, threadClient: client,
                                                hostId: reading.subject.host, postActions: { post in
                            AnyView(FieldQuotePicker(access: quoteAccess, subject: reading.subject, post: post,
                                                     restoring: reading.restoring, record: reading.record).id(quoteAccess.generation))
                        })
                    }
                } else { reader(snapshot) }
                #else
                reader(snapshot)
                #endif
            } else if reading.failed {
                Text("This host could not provide the Forum for this project.").padding()
            } else { ProgressView().padding() }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
    private func reader(_ snapshot: ForumSnapshot) -> some View {
        VaporForumWorkspaceView(snapshot: snapshot, selectedThreadId: $reading.thread, filter: $reading.filter,
                                selectedQuestion: $reading.question, threadClient: client, hostId: reading.subject.host)
    }

}
