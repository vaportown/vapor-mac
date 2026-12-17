// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

/// A device's troubleshooting and developer controls stay collapsed until requested.
public struct VaporAdvancedSettings<Content: View>: View {
    let detail: String
    @ViewBuilder let content: () -> Content
    @Binding private var expanded: Bool

    public init(_ detail: String, expanded: Binding<Bool>, @ViewBuilder content: @escaping () -> Content) {
        _expanded = expanded
        self.detail = detail
        self.content = content
    }

    public var body: some View {
        VaporDisclosure("Advanced", detail: detail, role: .description, expanded: $expanded, stacked: true,
                        identifier: "vapor.settings.advanced", content: content)
    }
}

/// A compact summary stays visible when its controls are collapsed.
public struct VaporDisclosure<Content: View>: View {
    let title: String
    public enum DetailRole { case label, description, identifier, excerpt, summary }
    let detail: String?
    let role: DetailRole
    @Binding var expanded: Bool
    let stacked: Bool
    let identifier: String?
    @ViewBuilder let content: () -> Content

    public init(_ title: String, detail: String? = nil, role: DetailRole = .label,
                expanded: Binding<Bool>, stacked: Bool = false,
                identifier: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.detail = detail
        self.role = role
        _expanded = expanded
        self.stacked = stacked
        self.identifier = identifier
        self.content = content
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let identifier { control.accessibilityIdentifier(identifier) } else { control }
            if expanded { content() }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var control: some View {
        Button {
            expanded.toggle()
        } label: {
            HStack(spacing: 10) {
                let labels = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
                    : AnyLayout(HStackLayout(spacing: 10))
                labels {
                    Text(verbatim: title).font(stacked ? VaporFont.regular(14) : VaporFont.bold(13)).foregroundStyle(VaporTheme.ink)
                    if let detail {
                        Group {
                            switch role {
                            case .label: Text(verbatim: detail).font(VaporFont.regular(12))
                            case .description: Text(verbatim: detail).font(VaporFont.reading(12))
                            case .identifier: Text(verbatim: detail).font(VaporFont.code(12))
                            case .summary:
                                VaporSummaryPreview(text: detail, size: 12)
                                    .multilineTextAlignment(.leading)
                            case .excerpt:
                                VaporMarkdownPreview(detail, size: 12, ink: VaporTheme.secondaryInk, prefix: SessionChapters.excerptPrefix)
                                    .lineLimit(3).multilineTextAlignment(.leading)
                            }
                        }
                        .foregroundStyle(VaporTheme.secondaryInk)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
                VaporGlyphIcon(glyph: expanded ? .chevronDown : .chevronRight, size: 14)
                    .foregroundStyle(VaporTheme.inkMuted).accessibilityHidden(true)
            }
            #if os(iOS)
            .frame(minHeight: 44)
            #else
            .frame(minHeight: stacked ? 44 : 26)
            #endif
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .markdownRowActions()
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
    }
}

// spec[impl summary.reader.disclosure]
struct VaporSummaryPreview: View {
    let text: String
    let size: CGFloat

    var body: some View {
        VaporMarkdownPreview(text, size: size, ink: VaporTheme.secondaryInk, prefix: "✦ ")
            .accessibilityLabel(Text(verbatim: "Summary. " + text))
    }
}
