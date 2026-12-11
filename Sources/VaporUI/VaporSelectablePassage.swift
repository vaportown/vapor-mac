// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import AppKit
import SwiftUI

public struct VaporSelectablePassage: NSViewRepresentable {
    let label: String
    let bodyText: String
    var initialRange: NSRange? = nil
    @Binding var selected: NSRange

    public init(bodyText: String, label: String, initialRange: NSRange? = nil, selected: Binding<NSRange>) {
        self.bodyText = bodyText
        self.label = label
        self.initialRange = initialRange
        _selected = selected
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
        let scroll = NSTextView.scrollableTextView()
        guard let text = scroll.documentView as? NSTextView else { return scroll }
        text.isEditable = false
        text.isRichText = false
        text.allowsUndo = false
        text.drawsBackground = false
        scroll.drawsBackground = false
        text.textColor = NSColor(VaporTheme.ink)
        text.textContainerInset = NSSize(width: 4, height: 4)
        text.setAccessibilityLabel(label)
        installText(in: text)
        text.delegate = context.coordinator
        return scroll
    }
    public func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let text = scroll.documentView as? NSTextView else { return }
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
    private func installText(in text: NSTextView) {
        text.string = bodyText
        let count = bodyText.utf16.count
        guard let initialRange, initialRange.location >= 0, initialRange.length >= 0,
              initialRange.location <= count, initialRange.length <= count - initialRange.location else { return }
        text.setSelectedRange(initialRange)
        text.scrollRangeToVisible(initialRange)
    }
}
#endif
