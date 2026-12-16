// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporML

/// A recording is a span in the editable prompt, separate from the surrounding writing.
/// spec[impl compose.editor.round-trip]
public struct TranscriptActions: View {
    public static let recordingHint = "Transcribe short prompts, long voice notes, or meetings. Ask everyone first."
    public static let lowInputHint = "Low recording level. Try moving closer to the microphone."
    let draft: CurrentPromptDraft
    let recording: UUID?
    @Environment(\.meetingNotes) private var notes
    @State private var review: UUID?
    @State private var selected: UUID?
    #if os(iOS)
    private let side: CGFloat = 44
    #else
    private let side: CGFloat = 28
    #endif

    public init(draft: CurrentPromptDraft, recording: UUID?) {
        self.draft = draft
        self.recording = recording
    }

    public var body: some View {
        let recordings = draft.transcripts.filter { $0.id != recording }
        if let last = recordings.indices.last {
            let index = recordings.firstIndex { $0.id == selected } ?? last
            let item = recordings[index]
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    if last > 0 {
                        step(.chevronLeft, "Previous recording", to: index - 1, in: recordings)
                        Text("\(index + 1) / \(last + 1)")
                            .accessibilityLabel("Recording \(index + 1) of \(last + 1)")
                        step(.chevronRight, "Next recording", to: index + 1, in: recordings)
                    } else {
                        VaporGlyphIcon(glyph: .mic, size: 12)
                    }
                    Text(label(item)).fixedSize()
                    if let range = Range(item.range, in: draft.body.text) {
                        let excerpt = draft.body.text[range].prefix(49)
                        Text(verbatim: excerpt.count > 48 ? String(excerpt.prefix(48)) + "…" : String(excerpt))
                            .font(VaporFont.reading(12))
                            .lineLimit(1)
                            .foregroundStyle(VaporTheme.inkMuted)
                    }
                }
                .font(VaporFont.regular(12))
                .foregroundStyle(VaporTheme.ink)
                if let notes, review == item.id, item.action != .summarize, recording == nil {
                    SaveMeetingNote(source: notes, draft: draft, item: item, cancel: { review = nil })
                        .id(item.id)
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) { actions(item) }.fixedSize()
                        VStack(alignment: .leading, spacing: 4) { actions(item) }
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: side < 44))
                }
            }
            .onChange(of: recordings.last?.id) { _, newest in selected = newest }
        }
    }

    private func step(_ glyph: VaporGlyph, _ title: String, to index: Int, in items: [TranscriptSegment]) -> some View {
        Button {
            guard items.indices.contains(index) else { return }
            let next = items[index].id
            VaporHaptics.selectionChanged(from: selected ?? items.last?.id, to: next)
            selected = next
        } label: { VaporGlyphIcon(glyph: glyph, size: side >= 44 ? 18 : 16) }
        .buttonStyle(VaporToolButtonStyle(side: side))
        .accessibilityLabel(title)
        .help(title)
        .disabled(!items.indices.contains(index))
    }

    private func label(_ item: TranscriptSegment) -> String {
        if draft.isTransforming(item.id) { return "Editing on device…" }
        if draft.unchangedTranscript == item.id { return "No changes" }
        switch item.action {
        case .cleanUp: return "Edited"
        case .summarize: return "Summary"
        case nil: return "Transcript"
        }
    }

    @ViewBuilder
    private func actions(_ item: TranscriptSegment) -> some View {
        if draft.isTransforming(item.id) {
            Button("Cancel edit") { draft.cancelTransform(item.id) }
        } else {
            if item.action != .cleanUp {
                command("Clean up", item, .cleanUp)
            }
            if item.action != .summarize {
                command("Summarize", item, .summarize)
            }
            if notes != nil, item.action != .summarize, recording == nil {
                Button("Save to Notes…") { review = item.id }
                    .accessibilityIdentifier("vapor.notes.review")
                    .disabled(draft.hasMarkedText || draft.hasUnfinishedSpeech)
            }
            if item.action != nil {
                Button("Restore original") { draft.restoreTranscript(item.id) }
                    .accessibilityHint("Restore this recording without changing other text.")
            }
        }
    }

    private func command(_ title: String, _ item: TranscriptSegment, _ action: TranscriptAction) -> some View {
        Button(title) {
            draft.transform(item.id, with: action, using: TranscriptProcessor.run)
        }
        .accessibilityHint("Edits only this recording on this device. You can restore the original.")
    }
}
