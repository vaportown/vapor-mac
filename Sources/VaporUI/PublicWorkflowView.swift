// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

public struct PublicWorkflowView: View {
    private let link: String
    private let selection: PublicWorkflowSelection?

    public init(link: String) {
        self.link = link
        self.selection = PublicWorkflowSelection.open(link)
    }

    public var body: some View {
        if let selection {
            WorkflowContents(selection: selection).id(link)
        } else {
            Text("This workflow revision or step is unavailable.")
                .accessibilityIdentifier("workflow-unavailable")
                .font(VaporFont.reading(15)).foregroundStyle(VaporTheme.ink)
                .padding()
        }
    }
}

private struct WorkflowContents: View {
    let document: PublicWorkflow
    @State private var index: Int
    @State private var history: [Int] = []
    @State private var expanded = false
    @State private var exampleID: String?
    @State private var position = 0

    init(selection: PublicWorkflowSelection) {
        document = selection.workflow
        _index = State(initialValue: selection.index)
    }

    private var step: PublicWorkflow.Step { document.steps[index] }
    private var example: PublicWorkflow.Example? { document.examples.first { $0.id == exampleID } }

    private func select(_ next: Int) {
        guard document.steps.indices.contains(next), next != index else { return }
        if history.count == 64 { history.removeFirst() }
        history.append(index)
        index = next
    }

    private func exampleButton(_ id: String?, label: String) -> some View {
        Button(label) {
            exampleID = id
            position = 0
        }
        .buttonStyle(VaporActionButtonStyle(variant: exampleID == id ? .accent : .secondary))
        .accessibilityIdentifier("workflow-example-" + (id ?? "definition"))
        .accessibilityAddTraits(exampleID == id ? .isSelected : [])
    }

    var body: some View {
        VaporSmoothScrollView(scrollToTopTrigger: index) {
            VStack(alignment: .leading, spacing: 14) {
                Text(document.title).font(VaporFont.bold(22)).accessibilityAddTraits(.isHeader)
                LazyVGrid(
                    columns: [.init(.adaptive(minimum: 132), alignment: .leading)], alignment: .leading,
                    spacing: 6
                ) {
                    let subset = expanded ? document.steps.count : min(12, document.steps.count)
                    ForEach(0..<subset, id: \.self) { i in
                        Button {
                            select(i)
                        } label: {
                            Text(document.steps[i].label).frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 6).frame(minHeight: 44)
                                .background(i == index ? VaporTheme.tabActiveBg : .clear)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(i == index ? .isSelected : [])
                        .accessibilityIdentifier("workflow-step-" + document.steps[i].id)
                    }
                }
                if document.steps.count > 12 && !expanded {
                    Button("Show all steps") { expanded = true }.buttonStyle(VaporActionButtonStyle())
                }
                Divider()
                Text(step.label).font(VaporFont.bold(18)).accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("workflow-step-heading")
                ForEach(Array(step.details.enumerated()), id: \.offset) { _, pair in
                    if pair.count == 2 {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(pair[0]).font(VaporFont.regular(12)).foregroundStyle(VaporTheme.inkMuted)
                            Text(pair[1]).font(VaporFont.reading(14)).textSelection(.enabled)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                ForEach(Array(document.edges.enumerated()), id: \.offset) { _, edge in
                    if edge.source == step.id,
                        let target = document.steps.firstIndex(where: { $0.id == edge.target })
                    {
                        Button("Inspect " + document.steps[target].label) { select(target) }
                            .buttonStyle(VaporActionButtonStyle())
                            .accessibilityHint(edge.condition)
                    }
                }
                if !document.examples.isEmpty {
                    Divider()
                    Text("Published examples").font(VaporFont.bold(15)).accessibilityAddTraits(.isHeader)
                    LazyVGrid(
                        columns: [.init(.adaptive(minimum: 138), alignment: .leading)], alignment: .leading
                    ) {
                        exampleButton(nil, label: "Definition only")
                        ForEach(document.examples) { item in
                            exampleButton(item.id, label: item.id.replacingOccurrences(of: "-", with: " "))
                        }
                    }
                }
                if let example {
                    Text("Observation \(position) of \(example.observations.count)")
                        .accessibilityIdentifier("workflow-time")
                    HStack {
                        Button("Earlier") { position -= 1 }.disabled(position == 0)
                            .accessibilityIdentifier("workflow-earlier")
                        Button("Later") { position += 1 }.disabled(position >= example.observations.count)
                            .accessibilityIdentifier("workflow-later")
                    }
                    .buttonStyle(VaporActionButtonStyle())
                    Text("\(step.label) · \(example.status(of: step.id, at: position) ?? "unobserved")")
                        .accessibilityIdentifier("workflow-example-state")
                }
                HStack {
                    if let url = document.link(to: step) {
                        ShareLink("Share step link", item: url).buttonStyle(VaporActionButtonStyle())
                    }
                    if !history.isEmpty {
                        Button("Back") { if let previous = history.popLast() { index = previous } }
                            .buttonStyle(VaporActionButtonStyle())
                            .accessibilityIdentifier("workflow-back")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
        .foregroundStyle(VaporTheme.ink)
        .background(VaporTheme.panelBg)
    }
}

/// The window keeps the referring pane mounted so a revoked or replaced source
/// can withdraw its reference even while the public definition is open.
@MainActor @Observable
private final class WorkflowNavigation {
    struct Target {
        let owner: UUID?
        let link: String
    }
    var target: Target?

    func reconcile(owner: UUID, links: [String]) {
        if let target, target.owner == owner, !links.contains(target.link) {
            self.target = nil
        }
    }
}

private struct WorkflowNavigationSurface: ViewModifier {
    @Binding var externalLink: String?
    @State private var navigation = WorkflowNavigation()

    func body(content: Content) -> some View {
        ZStack {
            content
                .environment(navigation)
                .opacity(navigation.target == nil ? 1 : 0)
                .accessibilityHidden(navigation.target != nil)
                .disabled(navigation.target != nil)
                .allowsHitTesting(navigation.target == nil)
            if let target = navigation.target {
                VStack(alignment: .trailing, spacing: 0) {
                    Button("Done") { navigation.target = nil }
                        .buttonStyle(VaporActionButtonStyle())
                        .keyboardShortcut(.cancelAction)
                        .padding([.top, .trailing])
                    PublicWorkflowView(link: target.link)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(VaporTheme.panelBg)
            }
        }
        .onChange(of: externalLink, initial: true) { _, link in
            if let link {
                navigation.target = .init(owner: nil, link: link)
                externalLink = nil
            }
        }
    }
}

extension View {
    /// Install once around the window or pane that owns navigation.
    public func publicWorkflowNavigation(externalLink: Binding<String?> = .constant(nil)) -> some View {
        modifier(WorkflowNavigationSurface(externalLink: externalLink))
    }
}

// The active pane owns this projection. A budget or status update can
// rebuild its controls while the Workflow references stay unchanged.
@MainActor
final class WorkflowReferences {
    let owner = UUID()
    private var source: MarkdownSource?
    private var links: [String] = []

    func read(_ next: MarkdownSource, using resolve: (String) -> [String]) -> [String] {
        if source != next {
            source = next
            links = resolve(next.text)
        }
        return links
    }

    func clear() {
        source = nil
        links = []
    }
}

public struct PublicWorkflowLinks: View {
    @Environment(WorkflowNavigation.self) private var navigation: WorkflowNavigation?
    @State private var references = WorkflowReferences()

    // The SDK bounds references in bytes, including the surrounding text.
    private let source: MarkdownSource

    public init(text: String) { source = MarkdownSource(text: text) }

    public var body: some View {
        if let navigation {
            let owner = references.owner
            let links = references.read(source, using: PublicWorkflowSelection.links(in:))
            VStack(alignment: .leading, spacing: 4) {
                ForEach(links, id: \.self) { link in
                    Button {
                        navigation.target = .init(owner: owner, link: link)
                    } label: {
                        if let selection = PublicWorkflowSelection.open(link) {
                            Text(
                                "\(selection.workflow.title) · \(selection.workflow.steps[selection.index].label)")
                        } else {
                            Text("Inspect workflow reference")
                        }
                    }
                    .buttonStyle(VaporActionButtonStyle())
                    .accessibilityIdentifier("workflow-open")
                }
            }
            .onChange(of: links) { _, links in navigation.reconcile(owner: owner, links: links) }
            .onDisappear {
                references.clear()
                navigation.reconcile(owner: owner, links: [])
            }
        }
    }
}
