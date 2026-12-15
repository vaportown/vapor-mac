// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporUI

@available(iOS 26, *)
struct IOSTabCanvas: View {
    let session: IOSTabSession
    let image: IOSTabImage
    @Environment(\.verticalSizeClass) private var verticalSize

    private struct Contact {
        let revision: UInt64
        let layout: IOSTabViewport
        let allowsRemote: Bool
        var dragged = false
    }

    @State private var zoom: CGFloat = 1
    @State private var pan = CGSize.zero
    @State private var contact: Contact?
    @State private var interrupted = false

    private var size: CGSize { CGSize(width: image.pixels.width, height: image.pixels.height) }

    var body: some View {
        let compact = verticalSize == .compact
        let layout = compact ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
        let toolbar = compact ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        return layout {
            GeometryReader { reader in
                let layout = IOSTabViewport(bounds: reader.size, image: size, zoom: zoom, pan: pan)
                Image(decorative: image.pixels, scale: 1)
                    .resizable()
                    .frame(width: layout.rect.width, height: layout.rect.height)
                    .position(x: layout.rect.midX, y: layout.rect.midY)
                    .frame(width: reader.size.width, height: reader.size.height)
                    .clipped()
                    .contentShape(Rectangle())
                    .gesture(gesture(layout))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Shared tab image")
                    .accessibilityIdentifier("ios.browser.page")
                    .accessibilityHint(session.canInteract
                        ? "Use the buttons to zoom or scroll. Read and type on your Mac."
                        : "Use the buttons to zoom. Read and type on your Mac.")
                    .accessibilityAddTraits(.isImage)
                    .accessibilityScrollAction { (direction: Edge) in
                        switch direction {
                        case .bottom: session.scroll(0.75, revision: image.revision)
                        case .top: session.scroll(-0.75, revision: image.revision)
                        default: break
                        }
                    }
                    .onChange(of: reader.size) { reset() }
            }
            .background(VaporTheme.fieldBg)

            if !compact { VaporHairline() }
            toolbar {
                icon("minus.magnifyingglass", "Zoom out", enabled: zoom > 1) { magnify(-0.5) }
                icon("plus.magnifyingglass", "Zoom in", enabled: zoom < 4) { magnify(0.5) }
                if !compact {
                    Text(zoom > 1 ? "Drag to pan" : (session.canInteract ? "Swipe to scroll" : ""))
                        .font(IOSType.meta)
                        .foregroundStyle(VaporTheme.inkMuted)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                }
                icon("arrow.up", "Scroll up", enabled: session.canInteract) { session.scroll(-0.75, revision: image.revision) }
                icon("arrow.down", "Scroll down", enabled: session.canInteract) { session.scroll(0.75, revision: image.revision) }
            }
            .padding(.horizontal, 4)
        }
        .onChange(of: size) { reset() }
        .onChange(of: image.origin) { reset() }
    }

    private func icon(_ symbol: String, _ title: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 16, weight: .medium))
                .frame(width: IOSMetric.touch, height: IOSMetric.touch)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(enabled ? VaporTheme.ink : VaporTheme.inactiveInk)
        .accessibilityLabel(title)
        .disabled(!enabled)
    }

    private func magnify(_ amount: CGFloat) {
        session.geometryChanged()
        if contact != nil { interrupted = true }
        contact = nil
        zoom = min(4, max(1, zoom + amount))
        if zoom == 1 { pan = .zero }
    }

    private func reset() { magnify(1 - zoom) }

    private func gesture(_ layout: IOSTabViewport) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { event in
                guard !interrupted else { return }
                if contact == nil {
                    // Review permits local inspection. A contact begun then can never become a remote tap.
                    let allowsRemote = session.canInteract
                    guard (allowsRemote || zoom > 1), layout.point(event.startLocation) != nil else {
                        interrupted = true
                        return
                    }
                    contact = Contact(revision: image.revision, layout: layout, allowsRemote: allowsRemote)
                }
                if hypot(event.translation.width, event.translation.height) > 6 { contact?.dragged = true }
                guard let start = contact, start.revision == image.revision, zoom > 1, start.dragged else { return }
                pan = start.layout.panned(by: event.translation)
            }
            .onEnded { event in
                defer { contact = nil; interrupted = false }
                guard let contact, contact.allowsRemote, contact.revision == image.revision, contact.layout == layout,
                      let point = layout.point(event.location) else { return }
                if !contact.dragged {
                    session.tap(point, revision: contact.revision)
                } else if zoom == 1, abs(event.translation.height) > abs(event.translation.width) {
                    session.scroll(-event.translation.height / layout.rect.height, revision: contact.revision)
                }
            }
    }
}
