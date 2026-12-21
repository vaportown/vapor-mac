// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Combine
import SwiftUI
import VaporCoreBindings
import VaporMacCore

/// Swift strings can compare equal with different byte offsets. Use the
/// same equality for SwiftUI input changes and the reader's cached body.
struct MarkdownSource: Equatable {
    let text: String

    static func == (lhs: Self, rhs: Self) -> Bool {
        SessionIdentity.same(lhs.text, rhs.text)
    }
}

/// Only one large body crosses the SDK boundary at a time. Waiting jobs
/// hold weak references, so replacing a view also releases its queued text.
@MainActor
final class MarkdownQueue {
    static let shared = MarkdownQueue()

    @MainActor final class Job {
        weak var reader: MarkdownReading?
        init(_ reader: MarkdownReading) { self.reader = reader }
    }

    private let parse: @Sendable (String) async -> [MarkdownReading.Entry]
    private var waiting: [Job] = []
    private var busy = false

    init(parse: @escaping @Sendable (String) async -> [MarkdownReading.Entry] = { MarkdownReading.project($0) }) {
        self.parse = parse
    }

    func submit(_ job: Job) {
        waiting.append(job)
        advance()
    }

    func remove(_ job: Job) {
        waiting.removeAll { $0 === job || $0.reader == nil }
    }

    private func advance() {
        guard !busy else { return }
        while !waiting.isEmpty {
            let job = waiting.removeFirst()
            guard let source = job.reader?.input(for: job) else { continue }
            busy = true
            Task.detached(priority: .userInitiated) { [parse] in
                let entries = await parse(source)
                await self.finish(job, entries)
            }
            return
        }
    }

    private func finish(_ job: Job, _ entries: [MarkdownReading.Entry]) {
        job.reader?.receive(job, entries)
        busy = false
        advance()
    }
}

/// One reader owns one body. No process cache keeps private messages alive after navigation.
@MainActor
final class MarkdownReading: ObservableObject {
    struct Entry: Identifiable, Sendable {
        let block: MarkdownBlock
        var sketch: ForumSketch? = nil
        var image: ForumImage? = nil
        var rows: [MarkdownBlock] = []
        let page: Int
        var captions: [Int: MarkdownWebLink.Caption] = [:]
        var id: UInt64 { rows.first?.start ?? block.start }
    }

    nonisolated static let runLimit = 96

    // A single line of styled spans and a tall, narrow table cost more to
    // lay out than plain prose of the same length. Count the stacked form too.
    private struct Cost {
        static let lineLimit = 48
        var bytes = 0
        var lines = 0
        var runs = 0
        var cells = 0

        mutating func count(_ block: MarkdownBlock) {
            lines += 1
            bytes += block.info.utf8.count
            cells += block.cells.count
            count(block.runs)
            for cell in block.cells { count(cell.runs) }
        }

        private mutating func count(_ parts: [MarkdownRun]) {
            runs += parts.count
            for part in parts {
                bytes += part.text.utf8.count
                for byte in part.text.utf8 where byte == 10 { lines += 1 }
            }
        }

        var fits: Bool { bytes <= 5_120 && lines <= Self.lineLimit && runs <= MarkdownReading.runLimit && cells <= 32 }
    }

    private static let inlineByteLimit = 2_048
    // Keep the link and its byte ranges local to the current reply. Most
    // readers never have this extra state.
    private final class Reply {
        let row: Data
        var spans: [MarkdownParagraph.Span]?
        var selected: MarkdownWebLink?
        var visible = true
        init(_ row: Data) { self.row = row }
    }

    private let queue: MarkdownQueue
    private var job: MarkdownQueue.Job?
    private var source: MarkdownSource?
    private var entries: [Entry]?
    private var reply: Reply?
    private(set) var preview = ""
    private(set) var projections = 0
    private(set) var page = 0
    private(set) var renderedHeight: CGFloat?

    init(queue: MarkdownQueue = .shared) { self.queue = queue }

    func rememberHeight(_ height: CGFloat, for projection: Int) {
        guard projection == projections, entries != nil, height.isFinite, height > 0 else { return }
        // Short replies fit the ordinary twelve-line preview.
        renderedHeight = height > 240 ? height : nil
    }

    // spec[impl markdown.rich.shared]
    func read(_ text: String, row: Data? = nil) -> [Entry]? {
        let next = MarkdownSource(text: text)
        if source == next && reply?.row == row { return entries }
        stop(projections)
        source = next
        reply = row.map(Reply.init)
        projections &+= 1
        page = 0
        if Self.fitsInline(text) {
            preview = ""
            entries = Self.project(text)
        } else {
            entries = nil
            // A replacement may find the reader well below the first screen.
            // Fill the reserved area with bounded text from the new source.
            preview = Self.literalPreview(text, limit: renderedHeight == nil ? 512 : Self.inlineByteLimit)
            if Self.containsMedia(preview) { preview = "Formatting…" }
        }
        return entries
    }

    // Only the latest short reply can keep a single native text container.
    // All other documents retain their ordinary block and page identities.
    func excerpt() -> [MarkdownParagraph.Span]? {
        guard let reply, let entries, entries.count == 1, let row = entries.first,
              row.block.kind == .paragraph else { return nil }
        if let spans = reply.spans { return spans }
        let spans = MarkdownParagraph.project(row.block.runs, block: row.block, captions: row.captions)
        reply.spans = spans
        return spans
    }

    private func visibleReply(_ revision: Int) -> Reply? {
        guard projections == revision, let reply, reply.visible else { return nil }
        return reply
    }

    // An accessibility action may arrive after the reader replaced the text.
    func disclosure(for revision: Int) -> Binding<MarkdownWebLink?> {
        Binding(get: { [weak self] in
            self?.visibleReply(revision)?.selected
        }, set: { [weak self] link in
            guard let self, let reply = self.visibleReply(revision) else { return }
            if let link, reply.spans?.contains(where: { $0.link == link }) != true { return }
            self.objectWillChange.send()
            reply.selected = link
        })
    }

    // Pinned cards and click handlers can outlive the paragraph they came
    // from. A repeated URL on a different turn needs its own activation.
    func openLink(for revision: Int, using action: OpenURLAction) -> OpenURLAction {
        OpenURLAction { [weak self] url in
            guard self?.visibleReply(revision)?.spans?.contains(where: { $0.link?.url == url }) == true else {
                return .discarded
            }
            action(url)
            return .handled
        }
    }

    // A few bytes per paragraph can still produce hundreds of blocks.
    // Keep a short reply within one page's line budget during layout.
    static func fitsInline(_ text: String) -> Bool {
        guard text.utf8.count <= inlineByteLimit, !containsMedia(text) else { return false }
        var lines = 1
        for byte in text.utf8 where byte == 10 || byte == 13 {
            lines += 1
            if lines > Cost.lineLimit { return false }
        }
        return true
    }

    nonisolated static func prefix(_ text: String, limit: Int) -> String {
        if text.utf8.count <= limit { return text }
        var prefix = ""
        for scalar in text.unicodeScalars {
            guard prefix.utf8.count + scalar.utf8.count <= limit else { break }
            prefix.unicodeScalars.append(scalar)
        }
        return prefix
    }

    // Bound the bytes before calling the SDK, even for a single huge
    // grapheme. Keep punctuation and make invisible controls visible.
    // spec[impl markdown.text.invisible-shown]
    nonisolated static func literalPreview(_ text: String, limit: Int) -> String {
        var prefix = prefix(text, limit: limit)
        var visible = markdownSource(source: prefix)
        // A control can expand to a dozen bytes. Shorten the input so the
        // visible excerpt ends with a complete mark.
        while visible.utf8.count > limit + limit / 2 {
            prefix = String(prefix.unicodeScalars.prefix(prefix.unicodeScalars.count / 2))
            visible = markdownSource(source: prefix)
        }
        return visible
    }

    func start(_ projection: Int) {
        guard projection == projections else { return }
        if let reply, !reply.visible {
            // A new appearance of the same text needs fresh actions.
            objectWillChange.send()
            projections &+= 1
            reply.visible = true
        }
        guard entries == nil, job == nil else { return }
        let request = MarkdownQueue.Job(self)
        job = request
        queue.submit(request)
    }

    func stop(_ projection: Int) {
        guard projection == projections else { return }
        reply?.visible = false
        reply?.selected = nil
        guard let job else { return }
        self.job = nil
        queue.remove(job)
    }

    fileprivate func input(for request: MarkdownQueue.Job) -> String? {
        request === job ? source?.text : nil
    }

    fileprivate func receive(_ request: MarkdownQueue.Job, _ result: [Entry]) {
        guard job === request else { return }
        objectWillChange.send()
        job = nil
        preview = ""
        entries = result
    }

    func showMore(_ projection: Int) {
        guard projection == projections, let last = entries?.last, last.page > page else { return }
        objectWillChange.send()
        page += 1
    }

    // A code block ending at the document edge can be an incomplete stream.
    // Require a complete, top-level, explicitly named pair of fences.
    nonisolated static func sketch(_ block: MarkdownBlock, in text: String) -> ForumSketch? {
        guard block.kind == .code, block.info == "vapor-sketch", block.quoteDepth == 0,
              block.end > block.start, block.end <= text.utf8.count,
              block.end - block.start <= 33_000 else { return nil }
        let bytes = text.utf8
        let start = bytes.index(bytes.startIndex, offsetBy: Int(block.start))
        let end = bytes.index(start, offsetBy: Int(block.end - block.start))
        let raw = String(decoding: bytes[start..<end], as: UTF8.self)
            .replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.hasPrefix("```vapor-sketch\n"), raw.hasSuffix("\n```") else { return nil }
        return ForumSketch.read(block.runs.map(\.text).joined())
    }

    nonisolated static func project(_ text: String) -> [Entry] {
        var entries: [Entry] = []
        let blocks = markdownDocument(source: text)
        var page = 0
        var cost = Cost()
        var index = 0
        while index < blocks.count {
            let block = blocks[index]
            index += 1
            var next = cost
            next.count(block)
            // Keep a header with the first row. Every subsequent page repeats
            // the header, with a stable identity from its first source row.
            let isTable = block.kind == .tableHeader
            let hasRows = isTable && index < blocks.count && blocks[index].kind == .tableRow
            if hasRows {
                next.count(blocks[index])
                next.count(block)
            }
            if !next.fits && !entries.isEmpty {
                page += 1
                next = Cost()
                next.count(block)
                if hasRows {
                    next.count(blocks[index])
                    next.count(block)
                }
            }
            var entry = Entry(block: block, sketch: sketch(block, in: text), image: image(block, in: text), page: page,
                              captions: MarkdownWebLink.captions(block, source: text))
            if hasRows {
                entry.rows.append(blocks[index])
                index += 1
                while index < blocks.count && blocks[index].kind == .tableRow {
                    var more = next
                    more.count(block)
                    more.count(blocks[index])
                    if !more.fits {
                        entries.append(entry)
                        page += 1
                        entry = Entry(block: block, page: page)
                        more = Cost()
                        more.count(block)
                        more.count(blocks[index])
                    }
                    entry.rows.append(blocks[index])
                    next = more
                    index += 1
                }
            }
            entries.append(entry)
            cost = next
        }
        return entries
    }
}

// A deferred document first draws a short excerpt. Readers with automatic
// continuation can wait for the real blocks before measuring their footer.
struct FormattedDocumentCount: PreferenceKey {
    static let defaultValue = 0
    static func reduce(value: inout Int, nextValue: () -> Int) {
        value += nextValue()
    }
}

/// Documents keep their block structure and selection. A bounded row
/// uses VaporMarkdownPreview. Editors keep the original UTF-8 source.
public struct VaporMarkdown: View {
    /// Review literal Markdown, including link targets and visible markers
    /// for otherwise hidden controls, before sharing it with another device.
    package static func visibleSource(_ text: String) -> String { markdownSource(source: text) }

    private let source: MarkdownSource
    private let size: CGFloat
    private let isTitle: Bool
    private let ink: Color
    private var savedImage: ForumImagePreview?
    private var fillsWidth = true
    private var excerptRow: Data?
    @StateObject private var reading = MarkdownReading()

    public init(_ source: String, size: CGFloat? = nil, isTitle: Bool = false, ink: Color = VaporTheme.ink) {
        self.ink = ink
        self.isTitle = isTitle
        self.source = MarkdownSource(text: source)
        #if os(iOS)
        self.size = size ?? 16
        #else
        self.size = size ?? 14
        #endif
    }

    /// Short requests hug their text. Keep the proposed width as a limit
    /// so long requests wrap, and let code and tables use all the space.
    package func fittingRequest(_ request: Bool = true) -> Self {
        var view = self
        view.fillsWidth = !request
        return view
    }

    #if os(macOS)
    package static func replyExcerpt(_ source: String, size: CGFloat, row: Data) -> Self {
        var view = Self(source, size: size)
        if MarkdownReading.fitsInline(source) { view.excerptRow = row }
        return view
    }
    #endif

    static func savedPost(_ source: String, image: ForumImagePreview?) -> Self {
        var view = Self(source)
        view.savedImage = image ?? { reference in
            AnyView(Label {
                Text(verbatim: reference.alt)
            } icon: {
                Image(systemName: "photo")
            })
        }
        return view
    }

    public var body: some View {
        let entries = reading.read(source.text, row: excerptRow)
        let projection = reading.projections
        let ready = entries != nil
        let excerpt = excerptRow != nil ? reading.excerpt() : nil
        let linked = excerpt?.contains(where: { $0.link != nil }) == true
        // Capture the disclosure with the observed document. A link press
        // changes this input even when the source and block have not changed.
        let disclosure = linked ? reading.disclosure(for: projection) : nil
        VStack(alignment: .leading, spacing: 9) {
            if let entries {
                let visible = entries.prefix { $0.page <= reading.page }
                ForEach(visible) { entry in
                    let block = MarkdownEntry(entry: entry, size: size, isTitle: isTitle, ink: ink, savedImage: savedImage,
                                              excerpt: excerpt, revision: linked ? projection : nil,
                                              reader: linked ? reading : nil, disclosure: disclosure)
                    if linked {
                        block
                            .onAppear { reading.start(projection) }
                            .onDisappear { reading.stop(projection) }
                    } else {
                        block
                    }
                }
                if visible.count < entries.count {
                    let page = reading.page
                    VaporPageFooter("More text", id: page) {
                        if reading.page == page { reading.showMore(projection) }
                    }
                }
            } else {
                Text(verbatim: reading.preview)
                    .font(isTitle ? VaporFont.bold(size) : VaporFont.reading(size))
                    .lineLimit(reading.renderedHeight == nil ? 12 : nil)
                    .frame(maxHeight: reading.renderedHeight, alignment: .topLeading)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityHint("Formatting the full document")
                    .onAppear { reading.start(projection) }
                    .onDisappear { reading.stop(projection) }
            }
        }
        // A new document still resets SwiftUI state. Only the one active
        // link paragraph keeps its native view as the reply changes.
        .id(linked ? 0 : projection)
        .transition(.identity)
        .preference(key: FormattedDocumentCount.self, value: ready ? 1 : 0)
        // Keep a live edit from shrinking the scroll range while its new
        // text is formatted. Only the height survives that replacement.
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { [reading] height in
            if ready { reading.rememberHeight(height, for: projection) }
        }
        .frame(maxWidth: fillsWidth ? .infinity : nil, minHeight: ready ? nil : reading.renderedHeight, alignment: .topLeading)
        .foregroundStyle(ink)
        .lineLimit(nil)
        .textSelection(.enabled)
    }
}

private struct MarkdownEntry: View {
    let entry: MarkdownReading.Entry
    let size: CGFloat
    let isTitle: Bool
    let ink: Color
    let savedImage: ForumImagePreview?
    let excerpt: [MarkdownParagraph.Span]?
    let revision: Int?
    let reader: MarkdownReading?
    let disclosure: Binding<MarkdownWebLink?>?
    @Environment(\.openURL) private var openURL
    @State private var selected: MarkdownWebLink?
    private var block: MarkdownBlock { entry.block }
    private var codeFont: Font { VaporFont.code(size - 1) }
    private var open: OpenURLAction {
        guard let revision, let reader else { return openURL }
        return reader.openLink(for: revision, using: openURL)
    }

    var body: some View {
        let selection = disclosure ?? $selected
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if !block.marker.isEmpty {
                Text(verbatim: block.marker).font(VaporFont.regular(size).monospacedDigit()).foregroundStyle(VaporTheme.secondaryInk)
                    .fixedSize()
            }
            VStack(alignment: .leading, spacing: 6) {
                contents
                    .tint(VaporTheme.accent)
                    .environment(\.openURL, MarkdownLinkActions.reveal(selection))
                if let selected = selection.wrappedValue {
                    MarkdownLinkActions(link: selected, dismiss: { selection.wrappedValue = nil })
                        .environment(\.openURL, open)
                        .id(selected.url)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.leading, leading)
        .padding(.leading, block.quoteDepth > 0 ? 10 : 0)
        .overlay(alignment: .leading) {
            if block.quoteDepth > 0 { Rectangle().fill(VaporTheme.rule).frame(width: 2) }
        }
    }

    private var leading: CGFloat {
        let depth = min(block.indent, 4)
        return CGFloat(depth) * 14 + CGFloat(min(block.quoteDepth, 3)) * 4
    }

    private func text(_ runs: [MarkdownRun], heading: CGFloat? = nil) -> some View {
        let spans = excerpt ?? MarkdownParagraph.project(runs, block: block, captions: entry.captions)
        return MarkdownParagraph(spans: spans, size: heading ?? size, title: isTitle || heading != nil,
                                 open: open, ink: ink, revision: revision)
    }

    @ViewBuilder private var contents: some View {
        switch block.kind {
        case .heading:
            let extra: CGFloat = block.level == 1 ? 5 : block.level == 2 ? 3 : 1
            text(block.runs, heading: size + extra)
                .accessibilityAddTraits(.isHeader)
        case .code:
            if let sketch = entry.sketch {
                ForumSketchView(sketch: sketch, source: codeText).id(Data(codeText.utf8))
            } else if let reference = entry.image, let savedImage {
                savedImage(reference).id(Data(codeText.utf8))
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    if !block.info.isEmpty {
                        Text(verbatim: block.info).font(VaporFont.regular(11)).foregroundStyle(VaporTheme.secondaryInk)
                    }
                    Text(verbatim: codeText).font(codeFont).lineSpacing(2)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 6))
            }
        case .rule:
            VaporHairline()
        case .tableHeader, .tableRow:
            table
        case .paragraph, .literal:
            text(block.runs).lineSpacing(3)
        }
    }

    private var codeText: String {
        let value = block.runs.map(\.text).joined()
        return value.hasSuffix("\n") ? String(value.dropLast()) : value
    }

    // spec[impl markdown.table.narrow]
    @ViewBuilder private var table: some View {
        ViewThatFits(in: .horizontal) {
            if block.cells.count <= 6 && entry.rows.count <= 32 {
                Grid(alignment: .topLeading, horizontalSpacing: 16, verticalSpacing: 6) {
                    GridRow {
                        ForEach(block.cells.indices, id: \.self) { index in
                            text(block.cells[index].runs, heading: size)
                        }
                    }
                    ForEach(entry.rows, id: \.start) { row in
                        GridRow {
                            ForEach(row.cells.indices, id: \.self) { index in
                                text(row.cells[index].runs)
                            }
                        }
                    }
                }
                .fixedSize()
            }
            VStack(alignment: .leading, spacing: 6) {
                if entry.rows.isEmpty {
                    ForEach(block.cells.indices, id: \.self) { index in
                        text(block.cells[index].runs, heading: size)
                    }
                }
                ForEach(entry.rows, id: \.start) { row in
                    if row.start != entry.rows.first?.start { VaporHairline(subtle: true) }
                    ForEach(row.cells.indices, id: \.self) { index in
                        VStack(alignment: .leading, spacing: 1) {
                            if block.cells.indices.contains(index) {
                                text(block.cells[index].runs, heading: size)
                            }
                            text(row.cells[index].runs)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
