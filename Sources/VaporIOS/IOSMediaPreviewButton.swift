// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporUI

struct IOSMediaPreviewButton: View {
    @State private var choosing = false

    var body: some View {
        IOSIconButton(glyph: .play, label: "Preview audio or video from Files") { choosing = true }
            .accessibilityHint("Plays the file without attaching it to your prompt.")
            .accessibilityIdentifier("vapor.media.choose")
            .modifier(MediaFilePreview(choosing: $choosing))
    }
}
