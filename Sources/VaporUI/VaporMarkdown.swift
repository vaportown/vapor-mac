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
        var rows: [MarkdownBlock] = []
        let page: Int
        var captions: [Int: MarkdownWebLink.Caption] = [:]
        var id: UInt64 { rows.first?.start ?? block.start }
    }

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

        var fits: Bool { bytes <= 5_120 && lines <= Self.lineLimit && runs <= 96 && cells <= 32 }
    }

    private static let inlineByteLimit = 2_048
    private let queue: MarkdownQueue
    private var job: MarkdownQueue.Job?
    private var source: MarkdownSource?
    private var entries: [Entry]?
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
    func read(_ text: String) -> [Entry]? {
        let next = MarkdownSource(text: text)
        if source == next { return entries }
        stop(projections)
        source = next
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
        }
        return entries
    }

    // A few bytes per paragraph can still produce hundreds of blocks.
    // Keep a short reply within one page's line budget during layout.
    private static func fitsInline(_ text: String) -> Bool {
        guard text.utf8.count <= inlineByteLimit else { return false }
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
        guard projection == projections, entries == nil, job == nil else { return }
        let request = MarkdownQueue.Job(self)
        job = request
        queue.submit(request)
    }

    func stop(_ projection: Int) {
        guard projection == projections, let job else { return }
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
            var entry = Entry(block: block, page: page, captions: MarkdownWebLink.captions(block, source: text))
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

/// A row keeps its own last result. The shared worker serializes short SDK
/// reads and holds no messages between calls.
actor MarkdownPreview {
    static let shared = MarkdownPreview()

    struct Input: Equatable, Sendable {
        let source: MarkdownSource
        let truncated: Bool

        init(_ text: String) {
            let prefix = MarkdownReading.prefix(text, limit: 1_024)
            source = MarkdownSource(text: prefix)
            truncated = prefix.utf8.count < text.utf8.count
        }

        /// An ordinary line needs no parser, task, or second layout. Start with
        /// a letter to exclude lists and keep all markup and controls on the SDK.
        var plainText: String? {
            let scalars = source.text.unicodeScalars
            guard !truncated, source.text.utf8.count <= 512, let first = scalars.first,
                  first.isASCII, first.properties.isAlphabetic, scalars.last != " ",
                  scalars.allSatisfy({
                      switch $0 {
                      case "A"..."Z", "a"..."z", "0"..."9", " ", "!", "'", "(", ")", ",", "-", ".", "/", ":", "?": true
                      default: false
                      }
                  }) else { return nil }
            return source.text
        }

        var fallback: String {
            let visible = MarkdownReading.literalPreview(source.text, limit: 512)
            return visible.replacingOccurrences(of: "\n", with: " ")
                + (truncated || source.text.utf8.count > 512 ? "…" : "")
        }
    }

    struct Row: Sendable {
        let input: Input
        let value: AttributedString

        func cached(for input: Input) -> AttributedString? {
            guard self.input == input else { return nil }
            // Resolve ink at display time so a palette change also reaches cached rows.
            var displayed = value
            for run in value.runs where run.inlinePresentationIntent?.contains(.code) == true {
                displayed[run.range].foregroundColor = VaporTheme.codeInk
            }
            return displayed
        }
    }

    // spec[impl markdown.rich.shared] spec[impl markdown.remote.no-fetch]
    func render(_ input: Input) -> Row? {
        guard !Task.isCancelled else { return nil }
        var value = AttributedString()
        var bytes = 0
        var parts = 0
        var clipped = false
        func append(_ text: String, _ style: InlinePresentationIntent = []) {
            guard !text.isEmpty, !clipped else { return }
            bytes += text.utf8.count
            parts += 1
            guard bytes <= 1_536, parts <= 32 else { clipped = true; return }
            var part = AttributedString(text.replacingOccurrences(of: "\n", with: " "))
            if !style.isEmpty { part.inlinePresentationIntent = style }
            value.append(part)
        }
        for block in markdownDocument(source: input.source.text) {
            if clipped { break }
            if block.kind == .rule { continue }
            if parts > 0 { append(block.marker.isEmpty ? " · " : " ") }
            if !block.marker.isEmpty { append(block.marker + " ") }
            let bold = block.kind == .heading || block.kind == .tableHeader
            let groups = block.cells.isEmpty ? [block.runs] : block.cells.map(\.runs)
            for (index, runs) in groups.enumerated() {
                if index > 0 { append(" · ") }
                for run in runs {
                    var style: InlinePresentationIntent = []
                    if run.strong || bold { style.insert(.stronglyEmphasized) }
                    if run.emphasis { style.insert(.emphasized) }
                    if run.strike { style.insert(.strikethrough) }
                    if run.code { style.insert(.code) }
                    append(run.text, style)
                }
            }
        }
        if value.characters.isEmpty { value = AttributedString(input.fallback) }
        else if clipped || input.truncated { value.append(AttributedString("…")) }
        return Row(input: input, value: value)
    }
}

/// A noninteractive excerpt of saved prose. The enclosing row supplies
/// its font and line limit. Keep the authored text for editing and copying.
public struct VaporMarkdownPreview: View {
    private let input: MarkdownPreview.Input
    private let prefix: String

    public init(_ source: String) { self.init(source, prefix: "") }

    init(_ source: String, prefix: String) {
        input = MarkdownPreview.Input(source)
        self.prefix = prefix
    }

    public var body: some View {
        if let text = input.plainText {
            Text(verbatim: prefix.isEmpty ? text : prefix + text)
        } else {
            Formatted(input: input, prefix: prefix)
        }
    }

    private struct Formatted: View {
        let input: MarkdownPreview.Input
        let prefix: String
        @State private var row: MarkdownPreview.Row?

        var body: some View {
            let cached = row?.cached(for: input)
            let value = cached ?? AttributedString(input.fallback)
            Text(prefix.isEmpty ? value : AttributedString(prefix) + value)
                .task(id: input) {
                    guard cached == nil, let ready = await MarkdownPreview.shared.render(input),
                          !Task.isCancelled else { return }
                    row = ready
                }
        }
    }
}

/// Use only for complete prose. Editors, selected source ranges, and partial
/// previews keep their original punctuation and offsets.
public struct VaporMarkdown: View {
    private let source: MarkdownSource
    private let size: CGFloat
    @StateObject private var reading = MarkdownReading()

    public init(_ source: String, size: CGFloat? = nil) {
        self.source = MarkdownSource(text: source)
        #if os(iOS)
        self.size = size ?? 16
        #else
        self.size = size ?? 14
        #endif
    }

    public var body: some View {
        let entries = reading.read(source.text)
        let projection = reading.projections
        let ready = entries != nil
        VStack(alignment: .leading, spacing: 9) {
            if let entries {
                let visible = entries.prefix { $0.page <= reading.page }
                ForEach(visible) { entry in
                    MarkdownEntry(entry: entry, size: size)
                }
                if visible.count < entries.count {
                    Button("Show more") { reading.showMore(projection) }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                        .accessibilityHint("Shows the next part of this document")
                }
            } else {
                Text(verbatim: reading.preview)
                    .font(VaporFont.prose(size))
                    .lineLimit(reading.renderedHeight == nil ? 12 : nil)
                    .frame(maxHeight: reading.renderedHeight, alignment: .topLeading)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityHint("Formatting the full document")
                    .onAppear { reading.start(projection) }
                    .onDisappear { reading.stop(projection) }
            }
        }
        .id(projection)
        .transition(.identity)
        // Keep a live edit from shrinking the scroll range while its new
        // text is formatted. Only the height survives that replacement.
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { [reading] height in
            if ready { reading.rememberHeight(height, for: projection) }
        }
        .frame(maxWidth: .infinity, minHeight: ready ? nil : reading.renderedHeight, alignment: .topLeading)
        .foregroundStyle(VaporTheme.ink)
        .lineLimit(nil)
        .textSelection(.enabled)
    }
}

private struct MarkdownEntry: View {
    let entry: MarkdownReading.Entry
    let size: CGFloat
    @State private var selected: MarkdownWebLink?
    private var block: MarkdownBlock { entry.block }
    private var bodyFont: Font { VaporFont.prose(size) }
    private var codeFont: Font { VaporFont.code(size - 1, inheriting: VaporFont.hostRegular(size - 1)) }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if !block.marker.isEmpty {
                Text(verbatim: block.marker).font(bodyFont.monospacedDigit()).foregroundStyle(VaporTheme.secondaryInk)
                    .fixedSize()
            }
            VStack(alignment: .leading, spacing: 6) {
                contents
                    .tint(VaporTheme.accent)
                    .environment(\.openURL, MarkdownLinkActions.reveal($selected))
                if let selected {
                    MarkdownLinkActions(link: selected, dismiss: { self.selected = nil })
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

    // Keep each paragraph selectable, including text on both sides of a link.
    private func text(_ runs: [MarkdownRun], font: Font? = nil) -> some View {
        var value = AttributedString()
        #if os(macOS)
        var actions = [MarkdownWebLink.Caption]()
        #endif
        let prose = font ?? bodyFont
        let code = codeFont
        // A single SDK run can contain hundreds of short web addresses.
        // Further addresses remain visible as text within the page budget.
        var remaining = MarkdownWebLink.limit - entry.captions.count
        for (index, original) in runs.enumerated() {
            if entry.captions[index - 1] != nil { continue }
            let caption = entry.captions[index]
            var part = original
            if let caption { part.text.removeLast(caption.name.count) }
            var face = part.code ? code : prose
            if part.strong { face = face.bold() }
            if part.emphasis { face = face.italic() }
            func append(_ text: String, link: MarkdownWebLink? = nil) {
                guard !text.isEmpty else { return }
                var run = AttributedString(text)
                run.font = face
                if part.strike { run.strikethroughStyle = .single }
                if part.code { run.foregroundColor = VaporTheme.codeInk }
                if let link {
                    if link.reference != nil {
                        let icon = VaporFontRegistry.isRegularAvailable
                        // Keep the chip edges with the glyph and label when a line wraps.
                        var badge = AttributedString(icon ? "\u{202F}\u{F09B}\u{00A0}" : "GitHub\u{00A0}")
                        badge.font = icon ? VaporFont.hostRegular(size - 1) : code
                        run.font = code
                        run = badge + run + AttributedString("\u{202F}")
                        run.backgroundColor = VaporTheme.accent.opacity(0.16)
                        run.foregroundColor = VaporTheme.ink
                    } else {
                        run.underlineStyle = .single
                        run.foregroundColor = VaporTheme.accent
                    }
                    run.link = link.url
                    #if os(macOS)
                    actions.append(.init(name: text, link: link))
                    #endif
                }
                value.append(run)
            }
            let links = block.kind == .literal ? [] : MarkdownWebLink.matches(part, limit: remaining)
            defer { if let caption { append(caption.name, link: caption.link) } }
            guard !links.isEmpty else { append(part.text); continue }
            remaining -= links.count
            var start = part.text.startIndex
            for (range, link) in links {
                append(String(part.text[start..<range.lowerBound]))
                append(link.reference?.label ?? link.url.absoluteString, link: link)
                start = range.upperBound
            }
            append(String(part.text[start...]))
        }
        #if os(macOS)
        return MarkdownParagraph(value: value, actions: actions)
        #else
        return Text(value)
        #endif
    }

    @ViewBuilder private var contents: some View {
        switch block.kind {
        case .heading:
            let extra: CGFloat = block.level == 1 ? 5 : block.level == 2 ? 3 : 1
            text(block.runs, font: VaporFont.prose(size + extra).bold())
                .accessibilityAddTraits(.isHeader)
        case .code:
            VStack(alignment: .leading, spacing: 5) {
                if !block.info.isEmpty {
                    Text(verbatim: block.info).font(VaporFont.regular(11)).foregroundStyle(VaporTheme.secondaryInk)
                }
                Text(verbatim: codeText).font(codeFont).lineSpacing(2)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 6))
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
                            text(block.cells[index].runs, font: bodyFont.bold())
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
                        text(block.cells[index].runs, font: bodyFont.bold())
                    }
                }
                ForEach(entry.rows, id: \.start) { row in
                    if row.start != entry.rows.first?.start { VaporHairline(subtle: true) }
                    ForEach(row.cells.indices, id: \.self) { index in
                        VStack(alignment: .leading, spacing: 1) {
                            if block.cells.indices.contains(index) {
                                text(block.cells[index].runs, font: bodyFont.bold())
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
