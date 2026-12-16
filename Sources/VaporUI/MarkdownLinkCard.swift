// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import SwiftUI

struct MarkdownLinkCard: View {
    let link: MarkdownWebLink
    let pinned: Bool
    let available: CGSize
    let previews: MarkdownLinkPreviews?
    let dismiss: () -> Void
    let displayed: () -> Void
    @State private var result: MarkdownLinkPreviews.Result?

    private var summary: MarkdownLinkSummary? {
        if case .summary(let value) = result { return value }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text(verbatim: link.forge?.name ?? link.url.host() ?? "")
                    .font(VaporFont.bold(12)).lineLimit(1)
                if let reference = link.reference {
                    Text(verbatim: reference.kind.rawValue)
                        .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.secondaryInk)
                }
                if let status = summary?.state {
                    Spacer(minLength: 0)
                    Text(verbatim: status)
                        .font(VaporFont.bold(11)).lineLimit(1)
                        .foregroundStyle(color(status))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(color(status).opacity(0.12), in: Capsule())
                }
            }
            if let summary, available.height > 300 {
                Text(verbatim: summary.title).font(VaporFont.reading(14)).lineLimit(2)
                if !summary.detail.isEmpty {
                    Text(verbatim: summary.detail).font(VaporFont.regular(11))
                        .foregroundStyle(VaporTheme.secondaryInk).lineLimit(1)
                }
            }
            if pinned {
                MarkdownLinkActions(link: link, dismiss: dismiss, addressHeight: max(48, available.height * 0.3))
            } else {
                let maxHeight = max(36, available.height - 160)
                Text(verbatim: link.url.absoluteString)
                    .font(VaporFont.regular(12)).lineLimit(nil)
                    .foregroundStyle(VaporTheme.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                        if size.height <= maxHeight && size.width <= available.width - 32 { displayed() }
                    }
                    .frame(maxHeight: maxHeight, alignment: .topLeading)
                    .clipped()
            }
        }
        .foregroundStyle(VaporTheme.ink)
        .frame(width: min(350, available.width - 40), alignment: .leading)
        .padding(10)
        .background(VaporTheme.panelBg, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(VaporTheme.rule))
        .shadow(color: .black.opacity(0.2), radius: 8, y: 3)
        // Only a deliberate hover or a pinned preview may start a lookup.
        // spec[impl markdown.remote.no-fetch]
        .task {
            guard let previews, let request = MarkdownLinkRequest(link) else { return }
            if let cached = previews.cached(request) { result = cached; return }
            if !pinned {
                do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            let response = await previews.preview(request)
            if !Task.isCancelled { result = response }
        }
    }

    private func color(_ status: String) -> Color {
        switch status {
        case "open", "merged", "success", "successful", "passed": VaporTheme.ok
        case "failed", "failure", "error": VaporTheme.err
        case "in progress", "running", "pending": VaporTheme.warn
        default: VaporTheme.secondaryInk
        }
    }
}
#endif
