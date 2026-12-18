// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

struct IOSFilePreview: View {
    let reader: NearbyFilePreview.Reader
    let offer: NearbyFilePreview.Offer
    let selection: PhonePanelOffer
    @Binding var full: Bool
    let compact: Bool
    @State private var display: NearbyFileDisplay?
    @State private var limit = 8_192

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text(verbatim: offer.label).font(IOSType.headline).lineLimit(2)
                Spacer()
                if !compact {
                    Button(full ? "Restore" : "Expand") { full.toggle() }
                        .buttonStyle(.ios(.secondary))
                        .accessibilityIdentifier("ios.files.expand")
                }
                Button("Done") { reader.collapse() }.buttonStyle(.ios(.secondary))
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("ios.files.done")
            }
            if reader.offer == offer, reader.content != nil, let display {
                switch display {
                case .text(let text):
                    let boundary = text.index(text.startIndex, offsetBy: limit, limitedBy: text.endIndex) ?? text.endIndex
                    VaporSmoothScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(verbatim: String(text[..<boundary]))
                                .font(VaporFont.code(14))
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("ios.files.text")
                            if boundary < text.endIndex {
                                Button("More text") { limit += 8_192 }.buttonStyle(.ios(.secondary))
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                case .image(let image):
                    Image(image, scale: 1, label: Text("Shared PNG preview")).resizable().scaledToFit()
                        .accessibilityIdentifier("ios.files.image")
                case .unavailable:
                    Text(offer.format == .png ? "This PNG couldn’t be opened." : "This file can’t be shown as text.")
                        .font(IOSType.reading)
                        .accessibilityIdentifier("ios.files.unavailable")
                    Text("Tap Done, then share another copy from your Mac.")
                        .font(IOSType.caption).foregroundStyle(VaporTheme.inkMuted)
                }
            } else {
                Text("Checking the preview with your Mac…").font(IOSType.reading)
                Spacer()
            }
        }
        .padding(IOSMetric.gutter)
        .foregroundStyle(VaporTheme.ink)
        .background(VaporTheme.panelBg)
        .task(id: reader.content == nil ? nil : selection.id) {
            display = nil
            if let next = await NearbyFileDisplay.load(reader, for: selection) { display = next }
        }
    }
}
