// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

// spec[impl forum.page.rich] spec[impl markdown.remote.no-fetch]
struct IOSForumImage: View {
    let image: ForumImage
    let open: (@MainActor () -> Void)?
    @Environment(\.scenePhase) private var phase

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label {
                Text(verbatim: image.alt)
                    .font(IOSType.reading)
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "photo")
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: image.alt))
            .accessibilityIdentifier("ios.forum.image.caption")
            if let open, phase == .active {
                Button("Open shared PNG") {
                    guard phase == .active else { return }
                    open()
                }
                .buttonStyle(.ios(.secondary))
                .accessibilityIdentifier("ios.forum.image.open")
            } else {
                Text("Connect with Read summaries. In Files on that Mac, share this PNG with your iPhone.")
                    .font(IOSType.caption)
                    .foregroundStyle(VaporTheme.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("ios.forum.image.guide")
            }
        }
        .privacySensitive()
    }
}
