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
    @State private var policy: PanelLibrary.Policy?
    @State private var expanded = false
    @State private var choices: [PanelLibrary.Choice] = []
    @State private var operation: Operation? = .check
    @State private var notice: String?
    @State private var limit = 8

    private enum Operation: Equatable {
        case check
        case change(Bool)
        case save(PanelLibrary.Choice)
    }

    var body: some View {
        // Capture the intent that scheduled this task. A delayed task from the
        // idle frame must not pick up a later button press and send it twice.
        let intent = operation
        VStack(alignment: .leading, spacing: 6) {
            VaporActionRow(spacing: 6) {
                Button(expanded ? "Hide settings" : "Automatic saving") { expanded.toggle() }
                if let policy {
                    Text(policy.enabled ? (policy.scope == .writing ? "On" : "Replies only") : "Off")
                        .foregroundStyle(VaporTheme.inkMuted)
                }
                if !choices.isEmpty {
                    Button("Choose links (\(choices.count))") { expanded = true }
                        .accessibilityIdentifier("vapor.links.choose")
                }
            }
            if expanded {
                Text(source.writingPolicy
                     ? "Save links on this Mac from prompts you send, replies, and personal notes you save. Drafts and meeting transcripts stay out. Turning this off keeps saved links."
                     : "Save eligible addresses from your sent session replies on this Mac. Drafts and meeting transcripts stay out. Saved addresses remain when you turn this off.")
                    .font(VaporFont.reading(12))
                    .fixedSize(horizontal: false, vertical: true)
                if let policy {
                    if source.writingPolicy && policy.scope == .replies {
                        Button("Include sent prompts and personal notes") { operation = .change(true) }
                            .accessibilityIdentifier("vapor.links.includeWriting")
                    }
                    Button(policy.enabled ? "Turn off automatic saving" : "Turn on automatic saving") {
                        operation = .change(!policy.enabled)
                    }
                    .accessibilityIdentifier("vapor.links.automatic")
                }
                if !choices.isEmpty {
                    Text("More than five links. Pick the ones to keep.").font(VaporFont.reading(12))
                    ForEach(Array(choices.prefix(limit)), id: \.self) { choice in
                        VStack(alignment: .leading, spacing: 4) {
                            MarkdownAddress(source: choice.url).fixedSize(horizontal: false, vertical: true)
                            Button(choice.personal ? "Save privately" : "Save to session") { operation = .save(choice) }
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
        .onDisappear {
            // Losing the view can interrupt a response after the host applied
            // a change. Returning reads the policy and never repeats a write.
            operation = .check
        }
        .task(id: intent) {
            guard let action = intent, !Task.isCancelled, operation == action else { return }
            defer { if !Task.isCancelled && operation == action { operation = nil } }
            notice = nil
            do {
                var desired: Bool?
                if case .change(let setting) = action { desired = setting }
                let current = try await source.policy(scope, change: desired, revision: desired == nil ? nil : policy?.revision)
                try Task.checkCancellation()
                policy = current
                let active = current.enabled && scope.kind == .session ? try await source.choices(scope) : []
                try Task.checkCancellation()
                choices = active
                if case .save(let choice) = action {
                    guard active.contains(choice) else { throw CancellationError() }
                    let item = try await source.save(scope, choice: choice)
                    if !Task.isCancelled { open(item.id) }
                }
            } catch {
                guard !Task.isCancelled else { return }
                choices = []
                policy = nil
                notice = "Couldn’t confirm automatic saving or the selected link. Refresh before trying again."
            }
        }
    }
}
#endif
