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

/// The person opens this read-only, project-filtered Forum on the selected record.
public struct VaporFieldDetail<Detail: View>: View {
    private struct Scope: Hashable {
        let subject: FieldSubject
        let mode: RelayConnectionMode?
    }
    private let subject: FieldSubject?
    private let client: VaporClient?
    private let projects: [ProjectInfo]
    private let detail: Detail
    @Environment(\.vaporFieldWindowWidth) private var width
    @State private var expanded: Scope?
    @State private var expandedSheet: Scope?

    public init(subject: FieldSubject?, client: VaporClient?, projects: [ProjectInfo], @ViewBuilder detail: () -> Detail) {
        self.subject = subject
        self.client = client
        self.projects = projects
        self.detail = detail()
    }

    public var body: some View {
        let scope = subject.map { Scope(subject: $0, mode: client?.mode) }
        let open = scope != nil && expanded == scope
        GeometryReader { geometry in
            let window = width == 0 ? geometry.size.width : width
            let beside = FieldPanelLayout.beside(window: window, detail: geometry.size.width)
            #if os(iOS)
            let compact = window < 620
            let needsSheet = FieldPanelLayout.needsCompactSheet(window: window, height: geometry.size.height)
            let sheet = compact && (needsSheet || (expandedSheet != nil && expandedSheet == scope))
            #else
            let sheet = false
            let compact = false
            #endif
            VStack(alignment: .leading, spacing: 0) {
                if scope != nil {
                    Button(open ? "Hide Field" : "Show Field") {
                        expandedSheet = nil
                        expanded = open ? nil : scope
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
                        panel(scope, expand: compact ? { expandedSheet = scope } : nil)
                            .frame(width: beside ? (geometry.size.width - 1) / 2 : nil,
                                   height: beside ? nil : geometry.size.height * 0.4)
                    }
                }
            }
            #if os(iOS)
            .sheet(isPresented: Binding(get: { open && sheet }, set: { if !$0 { expandedSheet = nil; expanded = nil } })) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Button("Close Field") { expandedSheet = nil; expanded = nil }.keyboardShortcut("j", modifiers: .command)
                        if !needsSheet {
                            Button("Show below detail") { expandedSheet = nil }
                        }
                    }.buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true)).padding(.horizontal)
                    panel(scope)
                }
                .padding(.top).presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
            }
            #endif
        }
        .preference(key: VaporFieldVisible.self, value: open)
    }

    @ViewBuilder private func panel(_ scope: Scope?, expand: (() -> Void)? = nil) -> some View {
        if let scope, let client, scope.subject.permits(client.mode, projects: projects) {
            ProjectForumPanel(subject: scope.subject, client: client, projects: projects, expand: expand).id(scope)
        } else {
            Text("Connect to the host with this registered project to read its Forum.")
                .font(VaporFont.regular(13)).padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}

private struct ProjectForumPanel: View {
    let subject: FieldSubject
    let client: VaporClient
    let projects: [ProjectInfo]
    let expand: (() -> Void)?
    @State private var snapshot: ForumSnapshot?
    @State private var failed = false
    @State private var refresh = 0
    @State private var thread: String?
    @State private var filter = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Forum").font(VaporFont.bold(13))
                Text(subject.project).font(VaporFont.regular(12)).foregroundStyle(VaporTheme.inkMuted).lineLimit(1)
                Spacer()
                if let expand {
                    Button("Expand", action: expand)
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                }
                Button("Refresh") { refresh += 1 }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
            }.padding(.horizontal, 12).padding(.vertical, 5)
            VaporHairline(subtle: true)
            if let snapshot {
                VaporForumWorkspaceView(snapshot: snapshot, selectedThreadId: $thread, filter: $filter)
            } else if failed {
                Text("This host could not provide the Forum for this project.").padding()
            } else { ProgressView().padding() }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: refresh) {
            failed = false
            do {
                let result = try await subject.read(using: client, projects: projects)
                try Task.checkCancellation()
                snapshot = result
            } catch {
                guard !Task.isCancelled else { return }
                snapshot = nil
                failed = true
            }
        }
    }
}
