// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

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
    struct Reference: Equatable, Sendable {
        let label: String
        let open: String
        let copy: String
        let value: String
    }

    let url: URL
    let reference: Reference?

    // spec[impl markdown.link.scheme-confirm]
    init?(_ text: String) {
        guard text.utf8.count <= 2_048, text.utf8.allSatisfy({ (33...126).contains($0) }),
              let target = URL(string: text, encodingInvalidCharacters: false),
              target.absoluteString == text, let scheme = target.scheme?.lowercased(),
              scheme == "https" || scheme == "http", target.user == nil, target.password == nil,
              let host = target.host(percentEncoded: true), !host.isEmpty, !host.contains("%"),
              target.port.map({ (1...65_535).contains($0) }) ?? true else { return nil }
        url = target
        reference = Self.github(target)
    }

    static let limit = 16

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

    private static func github(_ url: URL) -> Reference? {
        guard url.scheme?.lowercased() == "https", url.host()?.lowercased() == "github.com",
              url.port == nil else { return nil }
        let path = url.path(percentEncoded: true).dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard (4...5).contains(path.count), path.allSatisfy({ part in
            !part.isEmpty && part != "." && part != ".." && part.utf8.count <= 100
                && part.allSatisfy { $0.isLetter || $0.isNumber || "-._+".contains($0) }
        }) else { return nil }
        let repository = "\(path[0])/\(path[1])"
        let value = String(path[path.count - 1])
        switch (path[2], path.count) {
        case ("releases", 5) where path[3] == "tag":
            return Reference(label: "\(repository) \(value)", open: "Open release", copy: "Copy tag", value: value)
        case ("pull", 4), ("issues", 4):
            guard value.first != "0", value.allSatisfy(\.isNumber) else { return nil }
            let pull = path[2] == "pull"
            return Reference(label: "\(repository)#\(value)", open: pull ? "Open pull request" : "Open issue",
                             copy: "Copy reference", value: "\(repository)#\(value)")
        case ("commit", 4) where (7...40).contains(value.count) && value.allSatisfy(\.isHexDigit):
            return Reference(label: "\(repository)@\(value.prefix(8))", open: "Open commit",
                             copy: "Copy hash", value: value)
        default: return nil
        }
    }
}

#if os(macOS)
/// The selectable paragraph owns pointer interaction. Give VoiceOver
/// a separate Link for each destination with the same preview-first action.
// spec[impl markdown.link.target-shown] spec[impl markdown.link.person-opens]
struct MarkdownParagraph: View {
    let value: AttributedString
    let actions: [MarkdownWebLink.Caption]

    var body: some View {
        if actions.isEmpty {
            Text(value)
        } else {
            Text(value).accessibilityRepresentation {
                VStack(alignment: .leading) {
                    Text(verbatim: String(value.characters))
                    ForEach(actions.indices, id: \.self) { index in
                        let caption = actions[index]
                        Link(destination: caption.link.url) { Text(verbatim: caption.name) }
                            .accessibilityIdentifier("vapor.markdown.link")
                            .accessibilityHint("Review the full address before opening")
                    }
                }
                .accessibilityElement(children: .contain)
            }
        }
    }
}
#endif

// spec[impl markdown.link.target-shown] spec[impl markdown.link.person-opens]
struct MarkdownLinkActions: View {
    let link: MarkdownWebLink
    let dismiss: () -> Void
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

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: link.url.absoluteString)
                .font(VaporFont.regular(12)).textSelection(.enabled)
                .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
            VaporActionRow {
                Button(link.reference?.open ?? "Open link") {
                    openURL(link.url)
                    dismiss()
                }
                .accessibilityIdentifier("vapor.markdown.open")
                copyButton("Copy link", value: link.url.absoluteString)
                    .accessibilityIdentifier("vapor.markdown.copyLink")
                if let reference = link.reference {
                    copyButton(reference.copy, value: reference.value)
                        .accessibilityIdentifier("vapor.markdown.copyReference")
                }
                Button("Dismiss", action: dismiss)
                    .accessibilityIdentifier("vapor.markdown.dismiss")
            }
            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(VaporTheme.hoverFill, in: RoundedRectangle(cornerRadius: 6))
    }

    private func copyButton(_ label: String, value: String) -> some View {
        Button(copied == value ? "Copied" : label) {
            copy(value)
            copied = value
        }
    }
}
