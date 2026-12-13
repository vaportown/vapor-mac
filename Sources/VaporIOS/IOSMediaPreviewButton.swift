// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import UniformTypeIdentifiers
import VaporUI

struct IOSMediaPreviewButton: View {
    private struct Pick: Identifiable { let id = UUID() }
    @Environment(\.scenePhase) private var phase
    @State private var picker: Pick?
    @State private var request: UUID?
    @State private var preview: MediaFilePreview.Selection?

    var body: some View {
        IOSIconButton(glyph: .play, label: "Preview audio or video from Files") {
            let pick = Pick()
            request = pick.id
            picker = pick
        }
        .accessibilityHint("Plays the file without attaching it to your prompt.")
        .accessibilityIdentifier("vapor.media.choose")
        .reviewedDocumentPicker(selection: $picker, types: [.audio, .movie]) { selection, file in
            guard request == selection.id else { return }
            picker = nil
            request = nil
            if let file { preview = MediaFilePreview.Selection(file) }
        }
        .modifier(MediaFilePreview(selection: $preview))
        .onChange(of: phase) { _, phase in
            // A file already playing can continue while the phone is locked.
            guard phase == .background else { return }
            picker = nil
            request = nil
        }
    }
}
