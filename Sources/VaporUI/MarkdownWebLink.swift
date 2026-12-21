// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Observation
import SwiftUI
import VaporCoreBindings
import VaporMacCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Decorate visible web addresses in the SDK's prose. Code, raw markup,
/// degraded blocks, and the author's original text stay untouched.
// spec[impl markdown.core.one] spec[impl markdown.remote.no-fetch]
struct MarkdownWebLink: Equatable, Sendable {
    let url: URL
    let forge: MarkdownForge?
    let reference: Reference?

    var label: String {
        // Preserve spelling, escapes, port, query, and fragment, including
        // repeated slashes, exactly as the author supplied them.
        reference?.label ?? String(url.absoluteString.dropFirst((url.scheme?.count ?? 0) + 3))
    }

    // spec[impl markdown.link.scheme-confirm]
    init?(_ text: String) {
        guard text.utf8.count <= 2_048, text.utf8.allSatisfy({ (33...126).contains($0) }),
              let target = URL(string: text, encodingInvalidCharacters: false),
              target.absoluteString == text, let scheme = target.scheme?.lowercased(),
              scheme == "https" || scheme == "http", target.user == nil, target.password == nil,
              let host = target.host(percentEncoded: true), !host.isEmpty, !host.contains("%"),
              target.port.map({ (1...65_535).contains($0) }) ?? true else { return nil }
        url = target
        forge = MarkdownForge(target)
        reference = forge.flatMap { Reference.parse(target, forge: $0) }
    }

    // Keep the same upper bound as the reader for one dense paragraph.
    static let limit = MarkdownReading.runLimit

    struct Caption: Sendable {
        let name: String
        let link: MarkdownWebLink
    }

    /// The SDK appends each destination to its label but can merge the label
    /// with earlier prose. Reuse the composer's spans to recover the label
    /// only where the destination and the visible suffix both match byte for byte.
    // spec[impl markdown.link.target-shown] spec[impl markdown.source.utf8]
    static func captions(_ block: MarkdownBlock, source: String) -> [Int: Caption] {
        guard block.kind == .paragraph || block.kind == .heading,
              block.runs.contains(where: \.destination),
              block.start < block.end, block.end <= source.utf8.count,
              block.end - block.start <= 4_096 else { return [:] }
        let bytes = source.utf8
        let start = bytes.index(bytes.startIndex, offsetBy: Int(block.start))
        let end = bytes.index(start, offsetBy: Int(block.end - block.start))
        var destinations = block.runs.indices.filter {
            block.runs[$0].destination && block.runs[$0].text.hasPrefix(" (")
        }.makeIterator()
        var result: [Int: Caption] = [:]
        for line in MarkdownStyledText(String(decoding: bytes[start..<end], as: UTF8.self)).lines {
            let labels = line.style.spans.filter { $0.kind == .linkText }
            let targets = line.style.spans.filter { $0.kind == .linkDestination }
            guard labels.count == targets.count else { return [:] }
            for (label, target) in zip(labels, targets) {
                guard let index = destinations.next() else { return [:] }
                let address = String(decoding: line.text[target.range], as: UTF16.self)
                guard block.runs[index].text.utf8.elementsEqual(" (\(address))".utf8) else { return [:] }
                let name = String(decoding: line.text[label.range], as: UTF16.self)
                guard result.count < limit, index > 0,
                      !block.runs[index - 1].code, !block.runs[index - 1].destination,
                      !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      !name.contains("://"), let link = Self(address),
                      label.range.lowerBound < 2 || line.text[label.range.lowerBound - 2] != 0x21,
                      block.runs[index - 1].text.suffix(name.count).utf8.elementsEqual(name.utf8) else { continue }
                result[index - 1] = Caption(name: name, link: link)
            }
        }
        return destinations.next() == nil ? result : [:]
    }

    /// The SDK puts a named destination in its own run, surrounded by
    /// parentheses. Keep its punctuation intact. Bare URLs can be followed
    /// by sentence punctuation or enclosed in matching brackets.
    static func matches(_ run: MarkdownRun, limit: Int = Self.limit) -> [(Range<String.Index>, Self)] {
        let text = run.text
        guard !run.code, limit > 0, text.utf8.contains(58), text.contains("://") else { return [] }
        if run.destination {
            let address = text.hasPrefix(" (") && text.hasSuffix(")") ? text.dropFirst(2).dropLast() : text[...]
            guard let link = Self(String(address)) else { return [] }
            return [(address.startIndex..<address.endIndex, link)]
        }
        var result: [(Range<String.Index>, Self)] = []
        for word in text.split(whereSeparator: \.isWhitespace) where word.contains("://") {
            var address = word.drop(while: { "([{\"'“‘".contains($0) })
            var unmatched = address.reduce(0) { $0 + ($1 == ")" ? 1 : $1 == "(" ? -1 : 0) }
            while let last = address.last {
                if last == ")" && unmatched > 0 {
                    unmatched -= 1
                } else if !".,;:!?]}\"'”’".contains(last) { break }
                address = address.dropLast()
            }
            if let link = Self(String(address)) {
                result.append((address.startIndex..<address.endIndex, link))
                if result.count == limit { break }
            }
        }
        return result
    }
}

/// A complete URL field, including a saved or shared address. Use the same
/// hit testing and preview as a paragraph without inferring sentence punctuation.
// spec[impl library.reader.chip] spec[impl markdown.link.target-shown]
public struct MarkdownAddress: View {
    private let source: String
    private let size: CGFloat
    private let compact: Bool
    @State private var selected: MarkdownWebLink?
    @Environment(\.openURL) private var openURL

    public init(source: String, size: CGFloat = 13, compact: Bool = false) {
        self.source = source
        self.size = size
        self.compact = compact
    }

    public var body: some View {
        if let span = MarkdownParagraph.Span.address(source) {
            VStack(alignment: .leading, spacing: 4) {
                MarkdownParagraph(spans: [span], size: size, title: false, open: openURL, compact: compact)
                    .markdownRowLinks(compact ? [span] : [])
                    .environment(\.openURL, MarkdownLinkActions.reveal($selected))
                if let selected, selected == span.link {
                    MarkdownLinkActions(link: selected, dismiss: { self.selected = nil })
                }
            }
            .onChange(of: source) { _, _ in selected = nil }
        } else {
            Text(verbatim: compact ? MarkdownReading.literalPreview(source, limit: 1_200) : source)
                .font(VaporFont.code(size - 1)).textSelection(.enabled)
        }
    }
}

// spec[impl markdown.link.target-shown] spec[impl markdown.link.person-opens]
struct MarkdownLinkActions: View {
    enum Choice: Equatable {
        case open, copy(String), dismiss
    }

    @MainActor @Observable final class Keyboard {
        var presented = false
        var focus: Choice?
        var copied: String?
    }

    let link: MarkdownWebLink
    let dismiss: () -> Void
    var addressHeight: CGFloat? = nil
    var isCurrent: (() -> Bool)? = nil
    var keyboard: Keyboard?
    var copy: (String) -> Void = { value in
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        #else
        UIPasteboard.general.string = value
        #endif
    }

    @Environment(\.openURL) private var openURL
    @State private var copied: String?

    static func reveal(_ selection: Binding<MarkdownWebLink?>) -> OpenURLAction {
        OpenURLAction { url in
            guard let link = MarkdownWebLink(url.absoluteString) else { return .discarded }
            selection.wrappedValue = link
            return .handled
        }
    }

    @ViewBuilder private var address: some View {
        let value = Text(verbatim: link.url.absoluteString)
            .font(VaporFont.code(12))
            .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
        if isCurrent == nil {
            value.textSelection(.enabled)
        } else {
            // Native Copy would bypass the live check before the next frame.
            // A guarded review always copies through the buttons below.
            value.textSelection(.disabled)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let addressHeight {
                ViewThatFits(in: .vertical) {
                    address
                    VaporSmoothScrollView { address }
                        .frame(height: addressHeight)
                }
                .frame(maxHeight: addressHeight, alignment: .topLeading)
            } else {
                address
            }
            #if os(macOS)
            // A live scene can lose permission while a lookup is pending.
            // Keep its review entirely local, even when the library is connected.
            if isCurrent == nil {
                SavedLinkAction(url: link.url, dismiss: dismiss)
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
            }
            #endif
            VaporActionRow {
                button(link.reference?.open ?? "Open link", .open)
                    .accessibilityIdentifier("vapor.markdown.open")
                button("Copy link", .copy(link.url.absoluteString))
                    .accessibilityIdentifier("vapor.markdown.copyLink")
                if let reference = link.reference {
                    button(reference.copy, .copy(reference.value))
                        .accessibilityIdentifier("vapor.markdown.copyReference")
                }
                button("Dismiss", .dismiss)
                    .accessibilityIdentifier("vapor.markdown.dismiss")
            }
            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VaporTheme.hoverFill, in: RoundedRectangle(cornerRadius: 6))
    }

    private func button(_ label: String, _ choice: Choice) -> some View {
        let confirmed = (keyboard?.copied ?? copied).map { Choice.copy($0) == choice } == true
        return Button(confirmed ? "Copied" : label) {
            if let keyboard { keyboard.focus = choice }
            perform(choice, open: openURL)
        }
        .overlay {
            if keyboard?.focus == choice {
                RoundedRectangle(cornerRadius: 6).strokeBorder(VaporTheme.accent, lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
    }

    private func perform(_ choice: Choice, open: OpenURLAction) {
        guard isCurrent?() != false else { dismiss(); return }
        switch choice {
        case .open:
            open(link.url)
            dismiss()
        case .copy(let value):
            copy(value)
            if let keyboard { keyboard.copied = value } else { copied = value }
        case .dismiss: dismiss()
        }
    }

    #if os(macOS)
    /// No default action. Holding the key that exposed the destination
    /// cannot confirm it, and the editor underneath keeps its composition.
    func handleKeyDown(_ event: NSEvent, open: OpenURLAction) -> Bool {
        guard let keyboard else { return false }
        let modifiers = event.modifierFlags.intersection([.shift, .control, .option, .command])
        switch event.keyCode {
        case 48:
            guard modifiers.isEmpty || modifiers == .shift else { return false }
            guard keyboard.presented, !event.isARepeat else { return true }
            guard isCurrent?() == true else { dismiss(); return true }
            var choices: [Choice] = [.open, .copy(link.url.absoluteString)]
            if let reference = link.reference { choices.append(.copy(reference.value)) }
            choices.append(.dismiss)
            if modifiers == .shift { choices.reverse() }
            let next = keyboard.focus.flatMap { choices.firstIndex(of: $0) }.map { ($0 + 1) % choices.count } ?? 0
            keyboard.focus = choices[next]
            return true
        case 36, 76, 49:
            guard keyboard.presented, modifiers.isEmpty, !event.isARepeat, let choice = keyboard.focus else { return true }
            perform(choice, open: open)
            return true
        default: return false
        }
    }
    #endif
}
