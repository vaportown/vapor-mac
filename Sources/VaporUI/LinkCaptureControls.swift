// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import SwiftUI
import VaporMacCore

// spec[impl library.capture.prompt-links+2] spec[ref library.capture.per-writing-limit]
struct LinkCaptureControls: View {
    let source: PanelLibrary
    let scope: FieldSubject
    let open: (String) -> Void
    @State private var enabled: Bool?
    @State private var expanded = false
    @State private var choices: [String] = []
    @State private var operation: Operation? = .check
    @State private var notice: String?
    @State private var limit = 8

    private enum Operation: Equatable {
        case check
        case change(Bool)
        case save(String)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            VaporActionRow(spacing: 6) {
                Button(expanded ? "Hide settings" : "Automatic saving") { expanded.toggle() }
                if let enabled { Text(enabled ? "On" : "Off").foregroundStyle(VaporTheme.inkMuted) }
                if !choices.isEmpty {
                    Button("Choose links (\(choices.count))") { expanded = true }
                        .accessibilityIdentifier("vapor.links.choose")
                }
            }
            if expanded {
                Text("Save eligible addresses from your sent session replies on this Mac. Drafts and meeting transcripts stay out. Saved addresses remain when you turn this off.")
                    .font(VaporFont.reading(12))
                    .fixedSize(horizontal: false, vertical: true)
                if let enabled {
                    Button(enabled ? "Turn off automatic saving" : "Turn on automatic saving") {
                        operation = .change(!enabled)
                    }
                    .accessibilityIdentifier("vapor.links.automatic")
                }
                if !choices.isEmpty {
                    Text("More than five links in one reply. Pick the ones to keep.").font(VaporFont.reading(12))
                    ForEach(Array(choices.prefix(limit)), id: \.self) { url in
                        VStack(alignment: .leading, spacing: 4) {
                            MarkdownAddress(source: url).fixedSize(horizontal: false, vertical: true)
                            Button("Save address") { operation = .save(url) }
                        }
                        .padding(6).frame(maxWidth: .infinity, alignment: .leading)
                        .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 6))
                    }
                    if choices.count > limit { VaporPageFooter("More links", limit: $limit, step: 8) }
                }
            }
            if let notice {
                Text(verbatim: notice).font(VaporFont.reading(12)).foregroundStyle(VaporTheme.warn)
                Button("Check settings") { operation = .check }
            }
        }
        .disabled(operation != nil)
        .task(id: operation) {
            guard let action = operation else { return }
            defer { operation = nil }
            notice = nil
            do {
                var desired: Bool?
                if case .change(let setting) = action { desired = setting }
                let current = try await source.policy(scope, change: desired)
                try Task.checkCancellation()
                enabled = current
                let active = current && scope.kind == .session ? try await source.choices(scope) : []
                try Task.checkCancellation()
                choices = active
                if case .save(let url) = action {
                    guard active.contains(where: { $0.utf8.elementsEqual(url.utf8) }) else { throw CancellationError() }
                    let item = try await source.save(scope, url: url)
                    if !Task.isCancelled { open(item.id) }
                }
            } catch {
                guard !Task.isCancelled else { return }
                choices = []
                enabled = nil
                notice = "Couldn’t confirm automatic saving or the selected link. Refresh before trying again."
            }
        }
    }
}
#endif
