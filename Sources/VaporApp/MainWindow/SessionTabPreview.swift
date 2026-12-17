// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import VaporMacCore
import VaporUI

/// The active detail panel is the only owner of the thumbnail. Closing the
/// session, losing focus, or changing the document discards its pixels.
struct SessionTabPreview: View {
    let tab: SessionBrowserTab
    let source: any SessionTabSource
    let task: TaskRecord
    let compact: Bool
    @Binding var expanded: Bool

    @State private var preview: CGImage?
    @State private var onScreen = false

    var body: some View {
        Group {
            if let preview {
                SessionPreviewImage(image: preview, compact: compact, expanded: $expanded)
            } else {
                VaporGlyphIcon(glyph: .globe, size: 17)
                    .foregroundStyle(VaporTheme.inkSubtle)
                    .frame(width: compact ? 32 : 72, height: compact ? 24 : 48)
                    .background(RoundedRectangle(cornerRadius: 5).fill(VaporTheme.panelBg))
                    .accessibilityHidden(true)
            }
        }
        .background(ForegroundVisibility { visible in
            onScreen = visible
            if !visible { preview = nil }
        })
        .onChange(of: preview == nil) { _, missing in if missing { expanded = false } }
        .task(id: onScreen ? tab : nil) {
            await follow(isVisible: { onScreen }, show: { preview = $0 }, pause: { try await Task.sleep(for: .seconds(4)) })
        }
        .onDisappear { preview = nil; expanded = false }
    }

    func follow(isVisible: () -> Bool, show: (CGImage?) -> Void, pause: () async throws -> Void) async {
        while !Task.isCancelled, isVisible(), current {
            let image = await nextFrame()
            guard !Task.isCancelled else { return }
            guard isVisible(), current else { show(nil); return }
            // A form or another operation can withhold a frame while the same
            // document stays open. Clear the last frame and keep the cadence.
            show(image)
            do { try await pause() } catch { return }
        }
    }

    private func nextFrame() async -> CGImage? {
        guard let update = try? await source.perform("preview", on: tab),
              !Task.isCancelled, current, update.tab == tab, let data = update.preview else { return nil }
        return await Self.thumbnail(data)
    }

    private var current: Bool {
        tab.canPreview && tab.requestId == nil && source.tabs(for: task).contains {
            $0.tabId == tab.tabId && $0.link == tab.link && $0.documentId == tab.documentId
                && $0.canPreview && $0.requestId == nil
        }
    }

    @concurrent static func thumbnail(_ encoded: String) async -> CGImage? {
        guard encoded.utf8.count <= 350_000,
              let bytes = Data(base64Encoded: encoded),
              let image = CGImageSourceCreateWithData(bytes as CFData, nil),
              CGImageSourceGetType(image) == UTType.jpeg.identifier as CFString,
              CGImageSourceGetCount(image) == 1,
              let metadata = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
              let width = metadata[kCGImagePropertyPixelWidth] as? Int, (1...1024).contains(width),
              let height = metadata[kCGImagePropertyPixelHeight] as? Int, (1...1024).contains(height)
        else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(image, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 840,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }
}

/// Enlarge the same local frame without opening another browsing surface.
struct SessionPreviewImage: View {
    let image: CGImage
    let compact: Bool
    @Binding var expanded: Bool

    @Environment(VaporOverlayCoordinator.self) private var menus: VaporOverlayCoordinator?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
        let hint = expanded ? "Collapse page preview" : "Expand page preview"
        let button = Button {
            withAnimation(VaporMotion.animation(VaporMotion.reveal, reduceMotion: reduceMotion)) {
                expanded.toggle()
            }
        } label: {
            Image(decorative: image, scale: 2)
                .resizable()
                .scaledToFit()
                .frame(width: expanded ? nil : (compact ? 32 : 72), height: expanded ? nil : (compact ? 24 : 48))
                .frame(maxWidth: expanded ? 420 : nil, maxHeight: expanded ? 315 : nil)
                .background(VaporTheme.panelBg)
                .overlay(alignment: .topTrailing) {
                    if hovering || expanded {
                        VaporGlyphIcon(glyph: expanded ? .close : .search, size: 12)
                            .foregroundStyle(VaporTheme.ink)
                            .padding(4)
                            .background(VaporTheme.fieldBg, in: Circle())
                            .padding(2)
                            .transition(VaporMotion.inlineReveal(reduceMotion: reduceMotion))
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("vapor.session.browser.preview")
        .accessibilityLabel(hint)
        .onHover { hovering = $0 }

        if let menus {
            button.vaporActionHint(hint, id: "session.browser.preview", in: menus)
        } else {
            button.help(hint)
        }
    }
}

/// The scroll view mounts its entire document. Read the clip before asking
/// for pixels or starting map work, including after the window moves behind another app.
struct ForegroundVisibility: NSViewRepresentable {
    let report: (Bool) -> Void

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {
        view.report = report
        view.schedule()
    }

    static func dismantleNSView(_ view: Probe, coordinator: ()) {
        view.report = nil
        NotificationCenter.default.removeObserver(view)
    }

    final class Probe: NSView {
        var report: ((Bool) -> Void)?
        private var scheduled = false
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            if let window {
                for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
                    center.addObserver(self, selector: #selector(schedule), name: name, object: nil)
                }
                center.addObserver(self, selector: #selector(schedule), name: NSWindow.didChangeOcclusionStateNotification, object: window)
                if let clip = enclosingScrollView?.contentView {
                    clip.postsBoundsChangedNotifications = true
                    center.addObserver(self, selector: #selector(schedule), name: NSView.boundsDidChangeNotification, object: clip)
                }
            }
            schedule()
        }

        @objc func schedule() {
            guard !scheduled else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.scheduled = false
                self.report?(NSApp?.isActive == true && self.window?.occlusionState.contains(.visible) == true
                             && !self.visibleRect.isEmpty)
            }
        }
    }
}
