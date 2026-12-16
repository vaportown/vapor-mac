// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporCoreBindings

/// Keep the source and disclosure state on the reader. A status or clock
/// update must not reformat the prompt or reset someone's selection.
@MainActor
final class SubmittedPromptReading: ObservableObject {
    @MainActor final class Document {
        let source: MarkdownSource
        let fold: Bool
        let excerpt: String?
        // spec[ref markdown.text.invisible-shown]
        lazy var original = markdownSource(source: source.text)

        init(_ source: MarkdownSource, fold: Bool) {
            self.source = source
            self.fold = fold
            excerpt = fold && Self.isLong(source.text) ? MarkdownReading.literalPreview(source.text, limit: 2_048) : nil
        }

        private static func isLong(_ text: String) -> Bool {
            var lines = 1
            for (index, character) in text.enumerated() {
                if index >= 700 { return true }
                if character.isNewline {
                    lines += 1
                    if lines > 10 { return true }
                }
            }
            return false
        }
    }

    private var current: Document?

    func document(for source: MarkdownSource, fold: Bool) -> Document {
        if let current, current.fold == fold, current.source == source { return current }
        let next = Document(source, fold: fold)
        current = next
        return next
    }
}

/// Read a submitted prompt. Copy, reuse, and Mission drafts always use the
/// person's input, including indentation and Markdown delimiters.
public struct VaporSubmittedPrompt: View {
    private let source: MarkdownSource
    private let isTitle: Bool
    private let copy: (String) -> Void
    @StateObject private var reading = SubmittedPromptReading()

    public init(_ text: String, isTitle: Bool = false, copy: @escaping (String) -> Void) {
        source = MarkdownSource(text: text)
        self.isTitle = isTitle
        self.copy = copy
    }

    public static func draftBrief(hasPrompt: Bool, action: @escaping () -> Void) -> some View {
        let hint = hasPrompt ? "Review a brief based on this prompt before saving." : "Review the brief before saving."
        return Button("Draft Mission brief…", action: action)
            .accessibilityHint(hint)
            .help(hint)
            .accessibilityIdentifier("vapor.session.draftBrief")
    }

    public var body: some View {
        #if os(macOS)
        let fold = true
        #else
        let fold = false
        #endif
        let document = reading.document(for: source, fold: fold)
        PromptBody(document: document, isTitle: isTitle, copy: copy)
            .id(ObjectIdentifier(document))
    }
}

private struct PromptBody: View {
    let document: SubmittedPromptReading.Document
    let isTitle: Bool
    let copy: (String) -> Void
    @State private var original = false
    @State private var expanded = false
    @State private var copied = false
    #if os(macOS)
    private let size: CGFloat = 12
    private let labelSize: CGFloat = 11
    private let touch: CGFloat = 0
    #else
    private let size: CGFloat = 14
    private let labelSize: CGFloat = 12.5
    private let touch: CGFloat = 44
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if isTitle {
                passage.accessibilityAddTraits(.isHeader)
                actions
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Prompt").font(VaporFont.regular(labelSize)).foregroundStyle(VaporTheme.inkMuted)
                        .accessibilityAddTraits(.isHeader)
                        .fixedSize()
                    Spacer(minLength: 0)
                    actions
                }
                passage
                    .padding(.horizontal, 12).padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(VaporTheme.ruleSubtle, lineWidth: 0.5))
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .task(id: copied) {
            guard copied else { return }
            do { try await Task.sleep(for: .seconds(1.4)) } catch { return }
            copied = false
        }
    }

    @ViewBuilder private var passage: some View {
        if let excerpt = document.excerpt, !expanded {
            // An excerpt may end inside a code block. Format only the complete source.
            Text(verbatim: excerpt).font(isTitle ? VaporFont.bold(15) : VaporFont.reading(size)).lineSpacing(3)
                .lineLimit(10).textSelection(.enabled)
        } else if original {
            Text(verbatim: document.original)
                .font(VaporFont.code(size, inheriting: VaporFont.hostRegular(size)))
                .lineSpacing(3).lineLimit(nil).textSelection(.enabled)
        } else {
            // spec[impl markdown.rich.shared]
            VaporMarkdown(document.source.text, size: isTitle ? 15 : size, isTitle: isTitle)
        }
    }

    private var actions: some View {
        VaporActionRow {
            if document.excerpt != nil {
                Button {
                    expanded.toggle()
                    if !expanded { original = false }
                } label: {
                    Text(expanded ? "Show less" : "Show all").frame(minHeight: touch)
                }
                .accessibilityIdentifier("vapor.prompt.fold")
            }
            Button {
                original.toggle()
                expanded = true
            } label: {
                Text(original ? "Show formatted" : "Show original").frame(minHeight: touch)
            }
            .accessibilityIdentifier("vapor.prompt.original")
            Button {
                copy(document.source.text)
                copied = true
            } label: {
                HStack(spacing: 4) {
                    VaporGlyphIcon(glyph: copied ? .check : .copy, size: labelSize).accessibilityHidden(true)
                    Text(copied ? "Copied" : "Copy")
                }
                .foregroundStyle(copied ? VaporTheme.ok : VaporTheme.inkMuted)
                .frame(minWidth: touch, minHeight: touch).contentShape(Rectangle())
            }
            .accessibilityLabel(copied ? "Prompt copied" : "Copy prompt")
            .accessibilityHint("Copies the original prompt, including formatting.")
            .accessibilityIdentifier("vapor.main.detail.copyPrompt")
        }
        .buttonStyle(.plain).font(VaporFont.regular(labelSize)).foregroundStyle(VaporTheme.inkMuted)
    }
}
