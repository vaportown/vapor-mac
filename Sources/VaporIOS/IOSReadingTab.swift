// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import UIKit
import VaporMacCore
import VaporUI

/// The reader and the connection stay in the same navigation surface.
/// Keep the conversation mounted even while the article fills a short phone.
struct IOSReadingTab<Content: View>: View {
    let reader: NearbyReading.Reader
    let files: NearbyFilePreview.Reader
    let subject: FieldSubject
    let current: @MainActor @Sendable () -> Bool
    @Binding var input: IOSPairedInput.Invitation?
    @Binding var conversationVisible: Bool
    @ViewBuilder let conversation: () -> Content
    @Environment(\.scenePhase) private var scene
    @State private var full = false

    var body: some View {
        GeometryReader { geometry in
            let height = geometry.size.height
            let compact = height < 540
            let selection = scene == .active ? PhonePanelOffer(links: reader, files: files, subject: subject, current: current) : nil
            let expanded = selection != nil && (reader.expanded || files.expanded)
            let exclusive = expanded && (compact || full)
            let panelHeight = exclusive ? height : FieldPanelLayout.height(available: height, preferred: height * 0.55)
            VStack(spacing: 0) {
                if let selection, let offered = reader.offer {
                    if expanded {
                        IOSReadingPanel(reader: reader, offer: offered, full: $full, compact: compact,
                                        input: $input, current: current)
                            .id(selection.id)
                            .frame(height: panelHeight)
                            .clipped()
                            .privacySensitive()
                    } else {
                        tab(offered, selection: selection)
                    }
                } else if let selection, files.available {
                    if expanded {
                        Group {
                            if let file = files.viewing {
                                IOSFilePreview(reader: files, offer: file, selection: selection, full: $full, compact: compact)
                                    .id(files.selected?.id)
                            } else {
                                IOSFolderPreview(reader: files, full: $full, compact: compact)
                            }
                        }
                        .id(selection.id)
                        .frame(height: panelHeight)
                        .clipped()
                        .privacySensitive()
                    } else {
                        Button { open(selection) } label: {
                            if files.offer?.name != nil {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: selection.title).font(IOSType.headline)
                                        .lineLimit(1).truncationMode(.middle)
                                    Text(verbatim: "Files · " + selection.detail).font(IOSType.reading).lineLimit(2)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            } else {
                                Text(verbatim: "Files · " + selection.title + " · " + selection.detail)
                                    .font(IOSType.headline).lineLimit(2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .buttonStyle(.ios(.secondary, fill: true))
                        .padding(.horizontal, IOSMetric.gutter)
                        .accessibilityLabel(Text(verbatim: "Files · " + selection.title + " · " + selection.detail))
                        .accessibilityHint(files.folder == nil ? "Preview this file from your Mac." : "Browse the folder shared by your Mac.")
                        .accessibilityIdentifier("ios.files.open")
                        .privacySensitive()
                    }
                }
                conversation()
                    .frame(maxHeight: exclusive ? 0 : .infinity)
                    .clipped()
                    .allowsHitTesting(!exclusive)
                    .accessibilityHidden(exclusive)
            }
            .preference(key: PhonePanelSelection.self, value: selection)
            .onChange(of: scene == .active && !exclusive, initial: true) { _, visible in
                conversationVisible = visible
            }
            .onDisappear { conversationVisible = false }
            .onChange(of: selection?.id) { _, _ in full = false }
            .onChange(of: expanded) { _, open in if !open { full = false } }
        }
    }

    private func open(_ selection: PhonePanelOffer) {
        guard scene == .active, selection.open(in: subject) else { return }
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    // spec[impl library.reader.chip] spec[impl library.reader.open]
    private func tab(_ offer: NearbyReading.Offer, selection: PhonePanelOffer) -> some View {
        Button { open(selection) } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: (offer.pdf ? "Links · PDF · " : "Links · ") + offer.site)
                    .font(IOSType.caption).foregroundStyle(VaporTheme.inkMuted).lineLimit(2)
                Text(verbatim: offer.title).font(IOSType.headline).lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.ios(.secondary, fill: true))
        .padding(.horizontal, IOSMetric.gutter)
        .privacySensitive()
        .accessibilityLabel(Text(verbatim: offer.title + ", " + offer.site))
        .accessibilityHint("Read this saved link from your Mac.")
        .accessibilityIdentifier("ios.links.open")
    }
}

private struct IOSReadingPanel: View {
    let reader: NearbyReading.Reader
    let offer: NearbyReading.Offer
    @Binding var full: Bool
    let compact: Bool
    @Binding var input: IOSPairedInput.Invitation?
    let current: @MainActor () -> Bool
    @Environment(\.scenePhase) private var phase
    @State private var index = 0
    @State private var summaryVisible = false
    @State private var explainingEdit = false
    @State private var priorFull = false
    @State private var finding = false
    @State private var reviewing: UUID?
    @State private var scroll = VaporScrollController()

    var body: some View {
        VStack(spacing: 8) {
            if let opening = reader.opening, finding {
                IOSReadingSearch(reader: reader, offer: offer, opening: opening, current: current) {
                    finding = false
                    full = priorFull
                }
            } else if let opening = reader.opening, let reviewing, let input,
                      reviewing == input.id, input.current() {
                IOSReadingEdit(reader: reader, opening: opening, invitation: input, current: {
                    phase == .active && current() && self.input?.id == reviewing && input.current()
                }, cancel: cancelReview)
            } else {
                document
            }
        }
        .onChange(of: input?.id) { _, _ in
            explainingEdit = false
            if reviewing != nil { cancelReview() }
        }
        .padding(IOSMetric.gutter)
        .foregroundStyle(VaporTheme.ink)
        .background(VaporTheme.panelBg)
        .environment(\.vaporBlobSource, nil)
    }

    private func cancelReview() {
        reviewing = nil
        full = priorFull
    }

    // spec[impl library.reader.markdown]
    @ViewBuilder private var document: some View {
        let opening = reader.opening
        HStack {
            Text(verbatim: offer.site).font(IOSType.caption).lineLimit(2)
            Spacer()
            if let opening {
                IOSIconButton(glyph: .search, label: "Find in shared link") {
                    guard phase == .active, current(), reader.opening == opening else { return }
                    priorFull = full
                    full = true
                    finding = true
                }
                .accessibilityIdentifier("ios.links.find")
            }
            if !compact {
                Button(full ? "Restore" : "Expand") { full.toggle() }
                    .buttonStyle(.ios(.secondary))
                    .accessibilityIdentifier("ios.links.expand")
            }
            Button("Done") {
                guard phase == .active, current(), reader.offer == offer, reader.opening == opening else { return }
                reader.collapse()
            }.buttonStyle(.ios(.secondary))
                .keyboardShortcut(.cancelAction)
                .accessibilityHint("Return to shared links in this session.")
                .accessibilityIdentifier("ios.links.done")
        }
        if let article = reader.article {
            let pages = offer.pdf ? article.markdown.components(separatedBy: "\u{c}") : [article.markdown]
            let page = min(index, pages.count - 1)
            VaporSmoothScrollView(controller: scroll, initialOffsetY: scroll.verticalOffset) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(verbatim: offer.title).font(IOSType.title)
                        .accessibilityAddTraits(.isHeader)
                    if !article.summary.isEmpty {
                        HStack {
                            Button {
                                explainingEdit = false
                                summaryVisible.toggle()
                            } label: {
                                let label = SessionChapters.isExcerpt(article.summary) ? "Excerpt" : "✦ Summary"
                                Text(summaryVisible ? "Hide " + label : label)
                            }
                            .buttonStyle(.ios(.secondary))
                            .accessibilityIdentifier("ios.links.summary")
                            if summaryVisible, article.canRequestEdit, let input, input.current() {
                                Button("Ask to edit") {
                                    guard phase == .active, current(), self.input?.id == input.id,
                                          input.current(), reader.opening == opening else { return }
                                    priorFull = full
                                    full = true
                                    reviewing = input.id
                                }
                                .buttonStyle(.ios(.secondary))
                                .accessibilityIdentifier("ios.links.edit")
                            } else if summaryVisible, article.canRequestEdit {
                                Button(explainingEdit ? "Hide steps" : "How to edit") {
                                    explainingEdit.toggle()
                                }
                                .buttonStyle(.ios(.secondary))
                                .accessibilityIdentifier("ios.links.editHelp")
                            }
                        }
                        if summaryVisible, explainingEdit, article.canRequestEdit, input?.current() != true {
                            Text("On your Mac, choose Continue on iPhone for this session. Allow input and show the session code.")
                                .font(IOSType.caption).foregroundStyle(VaporTheme.inkMuted)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("ios.links.editSteps")
                        }
                        if summaryVisible { VaporMarkdown(article.summary, size: 15) }
                    }
                    IOSReadingPage(source: pages[page], pdf: offer.pdf)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(page)
            if pages.count > 1 {
                HStack {
                    Button("Previous") { scroll = VaporScrollController(); index = page - 1 }.disabled(page == 0)
                    Spacer()
                    Text("Page \(page + 1) of \(pages.count)").font(IOSType.caption)
                        .accessibilityIdentifier("ios.links.page")
                    Spacer()
                    Button("Next") { scroll = VaporScrollController(); index = page + 1 }.disabled(page + 1 == pages.count)
                        .accessibilityIdentifier("ios.links.next")
                }.buttonStyle(.ios(.secondary))
            }
        } else {
            Text("Reading from your Mac…").font(IOSType.reading)
            Spacer()
        }
    }
}

struct IOSReadingPage: View {
    let source: String
    let pdf: Bool

    var body: some View {
        if source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Text(pdf ? "No text on this page." : "No article text was saved.").font(IOSType.reading)
        } else {
            VaporMarkdown(source, size: 16)
        }
    }
}

private struct IOSReadingEdit: View {
    let reader: NearbyReading.Reader
    let opening: UUID
    let invitation: IOSPairedInput.Invitation
    let current: @MainActor () -> Bool
    let cancel: () -> Void
    @State private var request: NearbyReading.Reader.SummaryEdit?

    var body: some View {
        HStack {
            Text("Review edit request").font(IOSType.headline)
            Spacer()
            Button("Cancel", action: cancel).buttonStyle(.ios(.secondary))
        }
        VaporSmoothScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let offer = reader.offer {
                    Text(verbatim: offer.title).font(IOSType.title)
                    Text(verbatim: offer.site).font(IOSType.meta).foregroundStyle(VaporTheme.inkMuted)
                }
                Text("Ask your agent to include this summary in the saved Markdown. Two hashes identify the exact text. The request leaves out the article and summary.")
                if let request {
                    Text(verbatim: request.prompt).font(IOSType.body)
                        .accessibilityIdentifier("ios.links.request")
                }
                Text("Use the session code from your Mac to insert this request. You decide when to send it.")
            }
            .font(IOSType.reading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task {
            guard current(), let edit = await reader.reviewSummary(opening: opening, invitation: invitation.id,
                                                                   match: invitation.match),
                  !Task.isCancelled, current() else { return }
            request = edit
        }
        if let request {
            Button("Prepare request") {
                guard current() else { return }
                reader.stage(request, invitation: invitation.id)
            }
            .buttonStyle(.ios(.primary, fill: true))
            .accessibilityIdentifier("ios.links.prepare")
        }
    }
}
