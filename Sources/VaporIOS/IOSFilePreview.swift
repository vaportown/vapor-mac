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
            HStack(spacing: 6) {
                if reader.selected != nil {
                    Button { reader.backToFolder() } label: { Image(systemName: "chevron.backward") }
                        .buttonStyle(.ios(.secondary))
                        .accessibilityLabel("Back to folder")
                        .accessibilityIdentifier("ios.folder.back")
                }
                Text(verbatim: reader.selected?.name ?? offer.name ?? offer.label).font(IOSType.headline).lineLimit(2)
                    .truncationMode(.middle)
                    .accessibilityIdentifier("ios.files.title")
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
            if reader.viewing == offer, reader.content != nil, let display {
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
                    Text(reader.selected == nil ? "Tap Done, then share another copy from your Mac."
                         : "Go back to the folder to choose another file.")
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

// spec[impl files.preview.directory]
struct IOSFolderPreview: View {
    let reader: NearbyFilePreview.Reader
    @Binding var full: Bool
    let compact: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if let up = reader.page?.up {
                    Button { reader.choose(up) } label: { Image(systemName: "chevron.backward") }
                        .accessibilityLabel("Parent folder")
                        .accessibilityIdentifier("ios.folder.up")
                }
                Text(verbatim: reader.page?.name ?? "Shared folder")
                    .font(IOSType.headline).lineLimit(2).truncationMode(.middle)
                Spacer()
                if !compact {
                    Button(full ? "Restore" : "Expand") { full.toggle() }
                        .accessibilityIdentifier("ios.folder.expand")
                }
                Button("Done") { reader.collapse() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("ios.folder.done")
            }.buttonStyle(.ios(.secondary))
            if let page = reader.page {
                VaporSmoothScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        if page.items.isEmpty {
                            Text("No supported previews here.").font(IOSType.reading)
                                .accessibilityIdentifier("ios.folder.empty")
                        }
                        ForEach(page.items) { item in
                            Button { reader.choose(item.id) } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: item.file == nil ? "folder" : (item.file?.format == .png ? "photo" : "doc.text"))
                                        .accessibilityHidden(true)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(verbatim: item.name).font(IOSType.headline).lineLimit(2).truncationMode(.middle)
                                        Text(verbatim: detail(item)).font(IOSType.caption).foregroundStyle(VaporTheme.inkMuted)
                                    }
                                    Spacer(minLength: 0)
                                    Image(systemName: "chevron.forward").accessibilityHidden(true)
                                }
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            }
                            .buttonStyle(.ios(.secondary, fill: true))
                            .accessibilityIdentifier(item.file == nil ? "ios.folder.child" : "ios.folder.file")
                        }
                        if let next = page.next {
                            Button("Next page") { reader.choose(next) }
                                .buttonStyle(.ios(.secondary, fill: true))
                                .accessibilityIdentifier("ios.folder.next")
                        }
                        if page.limited {
                            Text("Some items can’t be previewed. Choose a smaller folder on the Mac to narrow the list.")
                                .font(IOSType.caption).foregroundStyle(VaporTheme.inkMuted)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                Text("Checking the folder with your Mac…").font(IOSType.reading)
                Spacer()
            }
        }
        .padding(IOSMetric.gutter)
        .foregroundStyle(VaporTheme.ink)
        .background(VaporTheme.panelBg)
    }

    private func detail(_ item: NearbyFolder.Page.Item) -> String {
        guard let file = item.file else { return "Folder" }
        return file.label + " · " + ByteCountFormatter.string(fromByteCount: Int64(file.bytes), countStyle: .file)
    }
}
