// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import SwiftUI
import VaporMacCore

struct LinkDestination {
    let subject: FieldSubject
    let open: @MainActor (String) -> Void
    let openFile: @MainActor (String) -> Void
}

extension EnvironmentValues {
    @Entry var linkDestination: LinkDestination?
}

/// Resolve only when the person opens a chip. An ordinary web address can
/// never trigger a network fetch, automatic save or replacement of a tab.
// spec[impl library.reader.chip]
struct SavedLinkAction: View {
    let url: URL
    let dismiss: () -> Void
    @Environment(\.panelLibrary) private var source
    @Environment(\.linkDestination) private var destination
    @State private var match: PanelLibrary.Item?

    var body: some View {
        if let destination, let source, source.links {
            Group {
                if let match {
                    Button {
                        destination.open(match.id)
                        dismiss()
                    } label: {
                        HStack(spacing: 5) {
                            VaporGlyphIcon(glyph: match.format == "pdf" ? .file : .external, size: 12)
                            Text(verbatim: "Read " + match.title).lineLimit(1)
                        }
                    }
                    .accessibilityIdentifier("vapor.links.read")
                    .help(match.source)
                } else {
                    Color.clear.frame(width: 0, height: 0)
                }
            }
            .task(id: destination.subject) {
                match = nil
                let url = url.absoluteString
                // Chips contain ASCII web addresses. A prefix covers long URLs
                // within the search cap. Only an exact address can open.
                let rows = try? await source.find(destination.subject, filter: .init(q: String(url.prefix(512))), semantic: false)
                guard !Task.isCancelled else { return }
                let saved = rows?.hits.map(\.item).filter { $0.url.utf8.elementsEqual(url.utf8) && $0.proposal_for == nil } ?? []
                match = saved.first(where: \.kept) ?? (saved.count == 1 ? saved.first : nil)
            }
        }
    }
}
#endif
