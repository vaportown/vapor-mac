// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI

/// Displays recent microphone peaks supplied by the active dictation session.
public struct VaporVoiceWaveform: View {
    let levels: [Float]

    public init(levels: [Float]) { self.levels = levels }

    public var body: some View {
        Canvas { context, size in
            let step = size.width / 24
            for (index, level) in levels.suffix(24).reversed().enumerated() {
                let height = max(1, min(size.height, CGFloat(level) * size.height))
                let rect = CGRect(x: size.width - CGFloat(index + 1) * step,
                                  y: (size.height - height) / 2, width: max(1, step - 1), height: height)
                context.fill(Path(roundedRect: rect, cornerRadius: 1), with: .color(VaporTheme.accent))
            }
        }
        .frame(width: 48, height: 16)
        .accessibilityHidden(true)
    }
}
