// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import SwiftUI
import VaporCoreBindings

/// Keep the source and disclosure state on the reader. A status or clock
/// update must not reformat the prompt or reset someone's selection.
@MainActor
final class SubmittedPromptReading: ObservableObject {
    @MainActor final class Document {
        let source: MarkdownSource
        let fold: Bool
        let collapsible: Bool
        // spec[ref markdown.text.invisible-shown]
        lazy var original = markdownSource(source: source.text)
        // Show the source switch whenever formatting, spacing or a
        // preview might make the visible request differ from its source.
        #if os(macOS)
        lazy var inlineCopy = !collapsible && MarkdownPreview.Input(source.text).plainText != nil &&
            !source.text.contains("  ")
        #else
        let inlineCopy = false
        #endif

        init(_ source: MarkdownSource, fold: Bool) {
            self.source = source
            self.fold = fold
            collapsible = fold && Self.isLong(source.text)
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
    private let inConversation: Bool
    private let copy: (String) -> Void
    @StateObject private var reading = SubmittedPromptReading()

    public init(_ text: String, isTitle: Bool = false, inConversation: Bool = false,
                copy: @escaping (String) -> Void) {
        source = MarkdownSource(text: text)
        self.isTitle = isTitle
        self.inConversation = inConversation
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
        PromptBody(document: document, isTitle: isTitle, inConversation: inConversation, copy: copy)
            .id(ObjectIdentifier(document))
    }
}

/// Place requests on the trailing side. The source and text selection stay
/// with the original Markdown view, including unfinished turns.
public struct VaporConversationRequest<Content: View>: View {
    private let content: Content

    public init(@ViewBuilder content: () -> Content) { self.content = content() }

    public var body: some View {
        content
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(VaporTheme.fieldBg)
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(VaporTheme.accent.opacity(0.075)))
            }
            .padding(.leading, 26)
            .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

private struct PromptBody: View {
    let document: SubmittedPromptReading.Document
    let isTitle: Bool
    let inConversation: Bool
    let copy: (String) -> Void
    @Environment(\.vaporReadingStyle) private var typography
    @State private var original = false
    @State private var expanded = false
    @State private var copied = false
    #if os(macOS)
    private var size: CGFloat { inConversation ? 13 : 12 }
    private let labelSize: CGFloat = 11
    private let touch: CGFloat = 0
    #else
    private var size: CGFloat { typography?.body ?? 14 }
    private let labelSize: CGFloat = 12.5
    private let touch: CGFloat = 44
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if isTitle {
                passage.accessibilityAddTraits(.isHeader)
                actions
            } else if inConversation {
                VaporConversationRequest {
                    if document.inlineCopy {
                        HStack(alignment: .top, spacing: 6) {
                            passage
                            copyButton(inline: true).fixedSize()
                        }
                    } else {
                        passage
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Submitted prompt")
                if !document.inlineCopy {
                    actions.frame(maxWidth: .infinity, alignment: .trailing)
                }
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
        // A prompt used as the session title is still authored text.
        // Its header trait is independent of the face used for the content.
        let pointSize = isTitle ? (typography?.title ?? 15) : size
        let interfaceTitle = isTitle && typography == nil
        let weight: Font.Weight? = isTitle && typography != nil ? .semibold : nil
        if document.collapsible, !expanded {
            VaporMarkdownPreview(document.source.text, size: pointSize, role: interfaceTitle ? .heading : .prose, selectable: true)
                .fontWeight(weight)
                .lineSpacing(3).lineLimit(10).textSelection(.enabled)
        } else if original {
            Text(verbatim: document.original)
                .font(VaporFont.code(size))
                .lineSpacing(3).lineLimit(nil).textSelection(.enabled)
        } else {
            // spec[impl markdown.rich.shared]
            VaporMarkdown(document.source.text, size: pointSize, isTitle: interfaceTitle)
                .fittingRequest(inConversation && !isTitle)
                .fontWeight(weight)
        }
    }

    private var actions: some View {
        let action = original ? "Show formatted" : "Show original"
        return VaporActionRow {
            if document.collapsible {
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
                Text(inConversation ? (original ? "Formatted" : "Original") : action)
                    .frame(minWidth: touch, minHeight: touch).contentShape(Rectangle())
            }
            .accessibilityLabel(inConversation ? action + " prompt" : action)
            .accessibilityIdentifier("vapor.prompt.original")
            copyButton(inline: false)
        }
        .buttonStyle(.plain).font(VaporFont.regular(labelSize)).foregroundStyle(VaporTheme.inkMuted)
    }

    private func copyButton(inline: Bool) -> some View {
        let target = inConversation ? max(20, touch) : touch
        return Button {
            copy(document.source.text)
            copied = true
        } label: {
            HStack(spacing: 4) {
                VaporGlyphIcon(glyph: copied ? .check : .copy, size: labelSize).accessibilityHidden(true)
                if !inConversation || (copied && !inline) { Text(copied ? "Copied" : "Copy") }
            }
            .foregroundStyle(copied ? VaporTheme.ok : VaporTheme.inkMuted)
            .frame(minWidth: target, minHeight: target).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Copy prompt")
        .accessibilityLabel(copied ? "Prompt copied" : "Copy prompt")
        .accessibilityHint("Copies the original prompt, including formatting.")
        .accessibilityIdentifier("vapor.main.detail.copyPrompt")
    }
}
