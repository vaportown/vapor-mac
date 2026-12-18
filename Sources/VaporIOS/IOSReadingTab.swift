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
                        IOSReadingPanel(reader: reader, offer: offered, full: $full, compact: compact)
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
                            Text(verbatim: "Files · " + selection.title + " · " + selection.detail)
                                .font(IOSType.headline).lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.ios(.secondary, fill: true))
                        .padding(.horizontal, IOSMetric.gutter)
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
            .onChange(of: selection?.id) { _, _ in full = false }
            .onChange(of: expanded) { _, open in if !open { full = false } }
        }
    }

    private func open(_ selection: PhonePanelOffer) {
        guard scene == .active, selection.open(in: subject) else { return }
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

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
    @State private var index = 0
    @State private var summaryVisible = false

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text(verbatim: offer.site).font(IOSType.caption).lineLimit(2)
                Spacer()
                if !compact {
                    Button(full ? "Restore" : "Expand") { full.toggle() }
                        .buttonStyle(.ios(.secondary))
                        .accessibilityIdentifier("ios.links.expand")
                }
                Button("Done") { reader.collapse() }.buttonStyle(.ios(.secondary))
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("ios.links.done")
            }
            if let article = reader.article {
                let pages = offer.pdf ? article.markdown.components(separatedBy: "\u{c}") : [article.markdown]
                let page = min(index, pages.count - 1)
                VaporSmoothScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(verbatim: offer.title).font(IOSType.title)
                            .accessibilityAddTraits(.isHeader)
                        if !article.summary.isEmpty {
                            Button {
                                summaryVisible.toggle()
                            } label: {
                                let label = SessionChapters.isExcerpt(article.summary) ? "Excerpt" : "✦ Summary"
                                Text(summaryVisible ? "Hide " + label : label)
                            }
                            .buttonStyle(.ios(.secondary))
                            .accessibilityIdentifier("ios.links.summary")
                            if summaryVisible { VaporMarkdown(article.summary, size: 15) }
                        }
                        if !pages[page].isEmpty {
                            VaporMarkdown(pages[page], size: 16)
                        } else {
                            Text(offer.pdf ? "No text on this page." : "No article text was saved.").font(IOSType.reading)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .id(page)
                if pages.count > 1 {
                    HStack {
                        Button("Previous") { index = page - 1 }.disabled(page == 0)
                        Spacer()
                        Text("Page \(page + 1) of \(pages.count)").font(IOSType.caption)
                            .accessibilityIdentifier("ios.links.page")
                        Spacer()
                        Button("Next") { index = page + 1 }.disabled(page + 1 == pages.count)
                            .accessibilityIdentifier("ios.links.next")
                    }.buttonStyle(.ios(.secondary))
                }
            } else {
                Text("Reading from your Mac…").font(IOSType.reading)
                Spacer()
            }
        }
        .padding(IOSMetric.gutter)
        .foregroundStyle(VaporTheme.ink)
        .background(VaporTheme.panelBg)
        .environment(\.vaporBlobSource, nil)
    }
}
