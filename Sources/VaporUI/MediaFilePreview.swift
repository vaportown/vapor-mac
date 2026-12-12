// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers

/// A temporary preview, independent of draft attachments and the file library.
/// spec[ref files.definition.explicit-act]
public struct MediaFilePreview: ViewModifier {
    private struct Selection: Identifiable {
        let id = UUID()
        let url: URL?
    }

    @Binding private var choosing: Bool
    @State private var selection: Selection?
    @State private var playback = MediaPreviewPlayback()

    public init(choosing: Binding<Bool>) { _choosing = choosing }

    public func body(content: Content) -> some View {
        content
            .fileImporter(isPresented: $choosing, allowedContentTypes: [.audio, .movie]) { result in
                selection = Selection(url: try? result.get())
            }
            .sheet(item: $selection, onDismiss: playback.close) { selected in
                VStack(spacing: 0) {
                    HStack {
                        Text(verbatim: selected.url?.lastPathComponent ?? "Media preview")
                            .font(VaporFont.bold(15)).lineLimit(1).truncationMode(.middle)
                            .accessibilityAddTraits(.isHeader)
                        Spacer()
                        Button("Close") {
                            playback.close()
                            selection = nil
                        }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary))
                        .accessibilityIdentifier("vapor.media.close")
                    }
                    .padding(.horizontal, 16).padding(.top, 12)
                    MediaPreviewView(playback: playback)
                        .font(VaporFont.regular(14))
                        .accessibilityIdentifier("vapor.media.preview")
                    Text(playback.player == nil ? "Preview only" : "Preview only. Tap the player to show controls.")
                        .font(VaporFont.regular(12.5))
                        .foregroundStyle(VaporTheme.inkMuted)
                        .padding(12)
                }
                .foregroundStyle(VaporTheme.ink)
                .background(VaporTheme.panelBg)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .task(id: selected.id) {
                    guard playback.player == nil, playback.message == nil else { return }
                    let worker = Task.detached(priority: .userInitiated) { () -> SelectedMediaSource? in
                        guard let url = selected.url, url.isFileURL, url.startAccessingSecurityScopedResource() else { return nil }
                        defer { url.stopAccessingSecurityScopedResource() }
                        return SelectedMediaSource.openSelection(url)
                    }
                    let source = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
                    guard !Task.isCancelled, selection?.id == selected.id else { return }
                    guard let source else { playback.failed(); return }
                    await playback.prepare(source)
                }
            }
    }
}
#endif
