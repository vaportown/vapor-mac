// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporUI

/// The line between the grid column and the panel beside it. Dragging it resizes the grid
/// column, and a double click hands the width back to the window. The line is drawn here
/// and the handle is an AppKit view over it: no split view, so the panes keep their own
/// title strips and the window drags by them as before.
struct PaneDivider: View {
    static let thickness: CGFloat = 0.5

    /// The grid column's width as drawn.
    let width: CGFloat
    /// The person set the width, so the line says a double click resets it.
    let isChosen: Bool
    /// The title strip's height. The handle starts below it, where the strip moves the window.
    let topInset: CGFloat
    /// The width asked for by a drag, or nil for the automatic one.
    let onChange: (CGFloat?) -> Void
    /// The drag ended, or a double click reset the width: the place to store it.
    let onCommit: () -> Void

    @State private var isActive = false
    @Environment(\.layoutDirection) private var direction

    // spec[impl ui.focus.navigation] spec[impl ui.panel.resizable]
    static func adjustment(_ key: KeyEquivalent, rtl: Bool) -> CGFloat? {
        guard key == .leftArrow || key == .rightArrow else { return nil }
        return widthDelta(key == .rightArrow ? 32 : -32, rtl: rtl)
    }

    static func widthDelta(_ travel: CGFloat, rtl: Bool) -> CGFloat {
        rtl ? -travel : travel
    }

    private func adjust(_ offset: CGFloat) {
        onChange(width + offset)
        onCommit()
    }

    /// How far the handle reaches from the line, into the panel only. The grid's overlay
    /// scroller sits against the other side of the line, and its knob keeps its clicks.
    private static let reach: CGFloat = 8

    var body: some View {
        Rectangle()
            .fill(VaporTheme.rule)
            .frame(width: Self.thickness)
            .overlay(
                Rectangle()
                    .fill(VaporTheme.focusRing)
                    .frame(width: 2)
                    .padding(.top, topInset)
                    .opacity(isActive ? 1 : 0)
                    .allowsHitTesting(false)
            )
            .overlay(alignment: .leading) {
                PaneDividerHandle(width: width, rtl: direction == .rightToLeft,
                                  onChange: onChange, onCommit: onCommit, onActive: { isActive = $0 })
                    .frame(width: Self.reach)
                    .padding(.top, topInset)
                    .panelResizeKeys { key in
                        guard let offset = Self.adjustment(key, rtl: direction == .rightToLeft) else { return false }
                        adjust(offset)
                        return true
                    }
                    .help(isChosen ? "Drag or use the arrow keys to resize. Double-click to fit the window."
                                   : "Drag or use the arrow keys to resize")
                    .accessibilityLabel("Resize the session grid")
                    .accessibilityValue("\(Int(width)) points")
                    .accessibilityAdjustableAction { adjust($0 == .increment ? 32 : -32) }
                    .accessibilityIdentifier("vapor.main.divider")
            }
            .animation(.easeOut(duration: 0.12), value: isActive)
    }
}

private struct PaneDividerHandle: NSViewRepresentable {
    let width: CGFloat
    let rtl: Bool
    let onChange: (CGFloat?) -> Void
    let onCommit: () -> Void
    let onActive: (Bool) -> Void

    func makeNSView(context: Context) -> HandleView {
        let view = HandleView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: HandleView, context: Context) {
        view.gridWidth = width
        view.rtl = rtl
        view.onChange = onChange
        view.onCommit = onCommit
        view.onActive = onActive
    }

    final class HandleView: NSView {
        var gridWidth: CGFloat = 0
        var rtl = false
        var onChange: ((CGFloat?) -> Void)?
        var onCommit: (() -> Void)?
        var onActive: ((Bool) -> Void)?

        /// Where the drag began: the pointer's x in the window and the width then.
        private var dragStart: (x: CGFloat, width: CGFloat)?
        private var isInside = false
        private var tracking: NSTrackingArea?

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .resizeLeftRight)
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            tracking = area
        }

        override func mouseEntered(with event: NSEvent) {
            isInside = true
            onActive?(true)
        }

        override func mouseExited(with event: NSEvent) {
            isInside = false
            if dragStart == nil { onActive?(false) }
        }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                dragStart = nil
                onChange?(nil)
                onCommit?()
                return
            }
            dragStart = (event.locationInWindow.x, gridWidth)
            onActive?(true)
        }

        override func mouseDragged(with event: NSEvent) {
            guard let dragStart else { return }
            // The pointer can run ahead of the line; keep the resize cursor until release.
            NSCursor.resizeLeftRight.set()
            let travel = event.locationInWindow.x - dragStart.x
            onChange?(dragStart.width + PaneDivider.widthDelta(travel, rtl: rtl))
        }

        override func mouseUp(with event: NSEvent) {
            if dragStart != nil { onCommit?() }
            dragStart = nil
            onActive?(isInside)
            window?.invalidateCursorRects(for: self)
        }
    }
}
