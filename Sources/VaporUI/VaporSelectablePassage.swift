// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import AppKit
import SwiftUI

public struct VaporSelectablePassage: NSViewRepresentable {
    let label: String
    let bodyText: String
    var initialRange: NSRange? = nil
    private let margin: VaporPageMargin?
    private var controller: VaporScrollController?
    private var restoringOffset = false
    @Binding var selected: NSRange

    public init(bodyText: String, label: String, initialRange: NSRange? = nil, margin: VaporPageMargin? = nil, selected: Binding<NSRange>) {
        self.bodyText = bodyText
        self.label = label
        self.initialRange = initialRange
        self.margin = margin
        _selected = selected
    }

    func controlled(by controller: VaporScrollController, restoringOffset: Bool) -> Self {
        var view = self
        view.controller = controller
        view.restoringOffset = restoringOffset
        return view
    }

    public final class Coordinator: NSObject, NSTextViewDelegate {
        var selected: Binding<NSRange>
        init(_ selected: Binding<NSRange>) { self.selected = selected }
        public func textViewDidChangeSelection(_ notification: Notification) {
            guard let text = notification.object as? NSTextView else { return }
            selected.wrappedValue = text.selectedRange()
        }
    }

    public func makeCoordinator() -> Coordinator { Coordinator($selected) }
    public func makeNSView(context: Context) -> NSScrollView {
        let scroll = VaporOverlayScrollView(frame: .zero)
        let text = NSTextView(frame: .zero)
        text.minSize = .zero
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.isSelectable = true
        text.isEditable = false
        text.isRichText = false
        text.allowsUndo = false
        text.drawsBackground = false
        scroll.documentView = text
        text.textColor = NSColor(VaporTheme.ink)
        text.textContainer?.lineFragmentPadding = 0
        text.textContainerInset = NSSize(width: margin?.rawValue ?? 9, height: 4)
        text.setAccessibilityLabel(label)
        installText(in: text, reveal: !restoringOffset)
        text.delegate = context.coordinator
        controller?.attach(scroll)
        return scroll
    }
    public func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let text = scroll.documentView as? NSTextView else { return }
        controller?.attach(scroll)
        context.coordinator.selected = $selected
        text.setAccessibilityLabel(label)
        if !text.string.utf8.elementsEqual(bodyText.utf8) {
            text.delegate = nil
            installText(in: text)
            text.delegate = context.coordinator
        }
        let name = VaporAppearanceModel.shared.typography.reading.registeredPostScriptName ?? VaporFontRegistry.regularPostScriptName
        let font = NSFont(name: name, size: 13) ?? .monospacedSystemFont(ofSize: 13, weight: .regular)
        if text.font != font { text.font = font }
        text.textColor = NSColor(VaporTheme.ink)
    }
    private func installText(in text: NSTextView, reveal: Bool = true) {
        text.string = bodyText
        let count = bodyText.utf16.count
        guard let initialRange, initialRange.location >= 0, initialRange.length >= 0,
              initialRange.location <= count, initialRange.length <= count - initialRange.location else { return }
        text.setSelectedRange(initialRange)
        if reveal { text.scrollRangeToVisible(initialRange) }
    }
}
#endif
