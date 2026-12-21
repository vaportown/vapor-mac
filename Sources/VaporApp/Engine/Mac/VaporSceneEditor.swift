// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit

/// One native input client per editing offer. AppKit owns composition, text
/// selection, undo and the caret, including input-method candidate placement.
@MainActor
final class VaporSceneEditor: NSView, NSTextViewDelegate {
    let target: VaporScene.Target
    let textView = VaporSceneField()
    private weak var owner: VaporSceneView?
    private let scroll = NSScrollView()
    private let promptMark = CAShapeLayer()
    private var installing = false
    private var lastText: String?
    private var lastRange: NSRange?
    private var lastFocus = false
    private var delivered: (String, NSRange)?
    private var appliedPalette: VaporSceneAppearance?

    override var isFlipped: Bool { true }

    init(owner: VaporSceneView, target: VaporScene.Target) {
        self.owner = owner
        self.target = target
        super.init(frame: .zero)
        setAccessibilityElement(false)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.masksToBounds = true
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 2, y: 1))
        path.addLine(to: CGPoint(x: 6, y: 5))
        path.addLine(to: CGPoint(x: 2, y: 9))
        promptMark.path = path
        promptMark.fillColor = nil
        promptMark.lineWidth = 1.35
        promptMark.lineCap = .round
        promptMark.lineJoin = .round
        layer?.addSublayer(promptMark)
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false
        scroll.hasVerticalScroller = false
        scroll.verticalScrollElasticity = .none
        scroll.wantsLayer = true
        scroll.layerContentsRedrawPolicy = .onSetNeedsDisplay
        textView.client = self
        textView.delegate = self
        textView.isEditable = true
        textView.isSelectable = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.drawsBackground = false
        textView.focusRingType = .none
        textView.allowsUndo = true
        textView.configurePromptEditing()
        textView.registerForDraggedTypes(textView.acceptableDragTypes)
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.lineFragmentPadding = VaporScene.ReplyLayout.padding
        scroll.documentView = textView
        addSubview(scroll)
        owner.addSubview(self)
        textView.setAccessibilityParent(owner)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard owner?.scene?.hit(point) == target else { return nil }
        let child = super.hitTest(point)
        return child === self ? nil : child
    }

    func update(_ node: VaporScene.Node, visible: CGRect, focused: Bool, selection: NSRange?,
                palette: VaporSceneAppearance) {
        installing = true
        defer { installing = false }
        frame = visible
        let rect = node.rect.offsetBy(dx: -visible.minX, dy: -visible.minY)
        let box = VaporScene.ReplyLayout.textBox(rect)
        promptMark.isHidden = box.minX - rect.minX < VaporScene.ReplyLayout.leading
        promptMark.frame = CGRect(x: rect.minX + 12, y: box.minY + 3, width: 10, height: 10)
        promptMark.contentsScale = window?.backingScaleFactor ?? 1
        promptMark.strokeColor = (focused || !node.text.isEmpty ? palette.accent : palette.muted).cgColor
        if scroll.frame != box {
            scroll.frame = box
            textView.minSize = box.size
            textView.setFrameSize(NSSize(width: box.width, height: max(box.height, textView.frame.height)))
            textView.sizeToFit()
        }
        textView.setAccessibilityIdentifier(node.identifier)
        textView.setAccessibilityLabel(node.label)
        let restyle = appliedPalette != palette
        if restyle || textView.hint?.string != node.label {
            let font = palette.type(.editor).font
            if textView.font != font {
                textView.font = font
                textView.typingAttributes[.font] = font
            }
            textView.hint = NSAttributedString(string: node.label, attributes: [.font: font, .foregroundColor: palette.muted])
            textView.setAccessibilityPlaceholderValue(node.label)
            textView.textColor = palette.ink
            textView.insertionPointColor = palette.accent
            textView.selectedTextAttributes = [.backgroundColor: palette.accent.withAlphaComponent(0.3)]
            appliedPalette = palette
        }
        let replaced = lastText?.utf8.elementsEqual(node.text.utf8) != true
        if replaced && !textView.string.utf8.elementsEqual(node.text.utf8) {
            if textView.hasMarkedText() { textView.unmarkText() }
            textView.string = node.text
            textView.undoManager?.removeAllActions()
            delivered = nil
        }
        if !textView.hasMarkedText(), replaced || lastRange != selection,
           textView.string.utf8.elementsEqual(node.text.utf8) {
            let end = NSRange(location: node.text.utf16.count, length: 0)
            let range = selection.flatMap { Range($0, in: node.text) == nil ? nil : $0 } ?? end
            if textView.selectedRange() != range { textView.setSelectedRange(range) }
            textView.scrollRangeToVisible(range)
            delivered = (node.text, range)
        }
        lastText = node.text
        lastRange = selection
        // A live reply must not reclaim focus from a sheet or another field.
        if let window, focused != lastFocus {
            lastFocus = focused
            if focused, window.firstResponder !== textView {
                window.makeFirstResponder(textView)
            } else if !focused, window.firstResponder === textView {
                window.makeFirstResponder(owner)
            }
        }
    }

    func retire() {
        owner = nil
        textView.client = nil
        textView.delegate = nil
        if window?.firstResponder === textView { window?.makeFirstResponder(nil) }
        if textView.hasMarkedText() { textView.unmarkText() }
        textView.string = ""
        textView.undoManager?.removeAllActions()
        textView.isEditable = false
        textView.hint = nil
        textView.setAccessibilityPlaceholderValue(nil)
        textView.setAccessibilityLabel(nil)
        textView.setAccessibilityIdentifier(nil)
        textView.setAccessibilityParent(nil)
        lastText = nil
        lastRange = nil
        delivered = nil
        removeFromSuperview()
    }

    func textDidChange(_ notification: Notification) { changed() }
    func textViewDidChangeSelection(_ notification: Notification) { changed() }

    private var current: VaporSceneView? {
        guard !installing, let owner, owner.editor === self, window != nil else { return nil }
        return owner
    }

    func focus() { current?.onInput?(.focus(target)) }

    func changed() {
        guard let send = current?.onInput, !textView.hasMarkedText(), !textView.inputInFlight else { return }
        let value = textView.string
        let range = textView.selectedRange()
        if let delivered, delivered.0.utf8.elementsEqual(value.utf8), delivered.1 == range { return }
        delivered = (value, range)
        send(.draft(target, value, range))
    }

    func submit() {
        guard !textView.hasMarkedText(), !textView.inputInFlight, window?.firstResponder === textView else { return }
        changed()
        guard window?.firstResponder === textView, let delivered,
              delivered.0.utf8.elementsEqual(textView.string.utf8), delivered.1 == textView.selectedRange() else { return }
        current?.onInput?(.submit(target))
    }

    /// A button can outlive an input event by one frame. Never submit the
    /// accepted draft while an input method is replacing it on screen.
    func containsCommittedText(_ draft: String) -> Bool {
        guard current != nil, textView.isEditable, !textView.hasMarkedText(),
              !textView.inputInFlight, let delivered else { return false }
        return delivered.0.utf8.elementsEqual(draft.utf8) && textView.string.utf8.elementsEqual(draft.utf8)
    }

    func key(_ key: VaporScene.Key) { current?.onInput?(.key(key)) }

    func context(_ event: NSEvent) {
        guard let live = current else { return }
        live.onInput?(.context(target, live.convert(event.locationInWindow, from: nil)))
    }
}

@MainActor
final class VaporSceneField: NSTextView {
    weak var client: VaporSceneEditor?
    var hint: NSAttributedString? {
        didSet { needsDisplay = true }
    }
    private let history = UndoManager()
    private var inputDepth = 0
    var inputInFlight: Bool { inputDepth > 0 }
    override var undoManager: UndoManager? { history }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty { hint?.draw(in: bounds.insetBy(dx: 2, dy: 0)) }
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { client?.focus() }
        return accepted
    }

    override func setMarkedText(_ text: Any, selectedRange: NSRange, replacementRange: NSRange) {
        inputDepth += 1
        super.setMarkedText(text, selectedRange: selectedRange, replacementRange: replacementRange)
        inputDepth -= 1
    }

    override func unmarkText() {
        inputDepth += 1
        super.unmarkText()
        inputDepth -= 1
        client?.changed()
    }

    override func insertText(_ text: Any, replacementRange: NSRange) {
        inputDepth += 1
        super.insertText(text, replacementRange: replacementRange)
        inputDepth -= 1
        client?.changed()
    }

    override func rightMouseDown(with event: NSEvent) { client?.context(event) }

    override func menu(for event: NSEvent) -> NSMenu? { nil }

    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }
    override var acceptableDragTypes: [NSPasteboard.PasteboardType] { [.string] }

    override func paste(_ sender: Any?) { _ = readSelection(from: .general, type: .string) }
    override func pasteAsPlainText(_ sender: Any?) { paste(sender) }
    override func pasteAsRichText(_ sender: Any?) { paste(sender) }

    override func readSelection(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard type == .string, isEditable, !inputInFlight, !hasMarkedText(),
              let text = pasteboard.string(forType: .string), !text.isEmpty else { return false }
        insertPromptText(text)
        return true
    }

    private func sendReturn(_ event: NSEvent) -> Bool {
        guard event.keyCode == 36 || event.keyCode == 76, !hasMarkedText(), !inputInFlight else { return false }
        let flags = event.modifierFlags.intersection([.command, .shift, .control, .option])
        guard flags.isEmpty || flags == .command else { return false }
        if isEditable, !event.isARepeat { client?.submit() }
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, !inputInFlight, event.modifierFlags.contains(.command),
           sendReturn(event) || handlePromptShortcut(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if sendReturn(event) { return }
        if window?.firstResponder === self, !inputInFlight, handlePromptShortcut(event) { return }
        if !hasMarkedText(), event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            switch event.keyCode {
            case 36, 76: if isEditable { insertNewline(nil) }; return
            case 53: client?.key(.escape); return
            case 48: client?.key(event.modifierFlags.contains(.shift) ? .backTab : .tab); return
            default: break
            }
        }
        super.keyDown(with: event)
    }
}
