// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

public extension EnvironmentValues {
    @Entry var vaporFieldWindowWidth: CGFloat = 0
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
    var thread: String?
    var question: String?
    var filter = ""
    var passagesFromSession = false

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
    @Environment(\.vaporFieldWindowWidth) private var width
    @State private var reading: FieldForumReading?

    public init(subject: FieldSubject?, client: VaporClient?, projects: [ProjectInfo], @ViewBuilder detail: () -> Detail) {
        self.subject = subject
        self.client = client
        self.projects = projects
        self.detail = detail()
    }

    public var body: some View {
        let open = reading?.matches(subject, mode: client?.mode) == true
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
                if let subject {
                    Button(open ? "Hide Field" : "Show Field") {
                        reading = open ? nil : FieldForumReading(subject, mode: client?.mode)
                    }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                        .keyboardShortcut("j", modifiers: .command)
                        .help(VaporShortcut.fieldPanel.labelling("Toggle Field"))
                        .accessibilityIdentifier("vapor.field.toggle")
                        .padding(.horizontal, 12).padding(.vertical, 4)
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
        .preference(key: VaporFieldVisible.self, value: open)
        .onChange(of: open) { _, open in if !open { reading = nil } }
        .onChange(of: allowed) { _, allowed in if !allowed && open { reading = nil } }
        .task(id: request) {
            guard let request, let reading, ObjectIdentifier(reading) == request.reading, let client else { return }
            reading.failed = false
            do {
                let result = try await reading.subject.read(using: client, projects: projects)
                try Task.checkCancellation()
                reading.snapshot = result
            } catch {
                guard !Task.isCancelled else { return }
                reading.snapshot = nil
                reading.failed = true
            }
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
                    Button(showPassages ? "Read Forum" : "Saved passages") { opened = nil; showPassages.toggle() }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                }
                #endif
                Button("Refresh") { reading.snapshot = nil; reading.refresh += 1 }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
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
                            AnyView(FieldQuotePicker(access: quoteAccess, subject: reading.subject, post: post))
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
