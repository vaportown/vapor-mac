// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VaporMacCore
import VaporUI

// MARK: - Attachment Store (`~/Library/Application Support/Vapor/Attachments`)

enum ComposerAttachmentError: Error {
    case unreadableImage
}

/// What a pasteboard (⌘V or a drop) contributes to the composer.
struct ComposerPasteboardContents {
    var attachments: [ComposerAttachment] = []
    /// Plain text to insert at the caret (line endings normalised to `\n`).
    var text: String?
    /// One-line, user-facing problems.
    var notices: [String] = []
}

/// Turns files, pasted screenshots and long pasted text into `ComposerAttachment`s.
/// The user's files are referenced in place; only pasted screenshots, collapsed pasted text and files
/// promised by a drag source are written, and only into the app's own attachments directory.
enum ComposerAttachmentStore {
    /// `~/Library/Application Support/Vapor/Attachments/` (created on demand, `0700`).
    static var directoryURL: URL {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent("Vapor", isDirectory: true)
            .appendingPathComponent("Attachments", isDirectory: true)
    }

    /// Attachments for existing files and folders, referenced in place (never copied or moved).
    /// Missing paths and duplicates within `urls` are skipped.
    static func importFileURLs(_ urls: [URL]) -> [ComposerAttachment] {
        importFiles(urls).attachments
    }

    /// Like `importFileURLs`, and also reports the names of paths that do not exist.
    static func importFiles(_ urls: [URL]) -> (attachments: [ComposerAttachment], missing: [String]) {
        var attachments: [ComposerAttachment] = []
        var missing: [String] = []
        var seen = Set<String>()
        for url in urls {
            // Finder can hand out file-reference URLs (`file:///.file/id=…`); resolve them to a path.
            let resolved = (url as NSURL).filePathURL ?? url
            guard resolved.isFileURL else { continue }
            let path = resolved.standardizedFileURL.path
            var isDirectory: ObjCBool = false
            guard ComposerPrompt.isSendablePath(path),
                  FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            else {
                missing.append(ComposerPrompt.displayName(forPath: path))
                continue
            }
            guard seen.insert(path).inserted else { continue }
            attachments.append(
                ComposerAttachment(
                    kind: ComposerPrompt.kind(forPath: path, isDirectory: isDirectory.boolValue),
                    path: path,
                    fileRevision: isDirectory.boolValue ? nil : SelectedAttachmentPreview.revision(at: path)
                )
            )
        }
        return (attachments, missing)
    }

    /// Writes `image` as a PNG into the attachments directory (a pasted screenshot has no file of its own).
    @MainActor
    static func importImage(_ image: NSImage) throws -> ComposerAttachment {
        try storeImage(png: pngData(from: image))
    }

    /// Writes long pasted text to a `.txt` file in the attachments directory, labelled "Pasted text (N lines)".
    static func importPastedText(_ text: String) throws -> ComposerAttachment {
        let url = try ComposerAttachmentFiles.write(
            Data(text.utf8),
            fileName: ComposerAttachmentFiles.fileName(prefix: "pasted-text", fileExtension: "txt"),
            in: directoryURL
        )
        return ComposerAttachment(
            kind: .text,
            path: url.path,
            displayName: ComposerPrompt.pastedTextDisplayName(for: text),
            fileRevision: SelectedAttachmentPreview.revision(at: url.path)
        )
    }

    /// File URLs become attachments; otherwise image data becomes a PNG attachment; otherwise plain text is
    /// returned for inline insertion, unless it is long enough to collapse into a "Pasted text" attachment.
    @MainActor
    static func attachments(from pasteboard: NSPasteboard) -> (attachments: [ComposerAttachment], text: String?) {
        let contents = contents(of: pasteboard)
        return (contents.attachments, contents.text)
    }

    /// `attachments(from:)` plus the problems worth telling the user about.
    @MainActor
    static func contents(of pasteboard: NSPasteboard, includingText: Bool = true) -> ComposerPasteboardContents {
        var result = ComposerPasteboardContents()

        let urls = fileURLs(on: pasteboard)
        if !urls.isEmpty {
            let imported = importFiles(urls)
            result.attachments = imported.attachments
            if let first = imported.missing.first {
                result.notices.append(
                    imported.missing.count == 1 ? "Couldn't attach \(first)" : "Couldn't attach \(imported.missing.count) files"
                )
            }
            return result
        }

        if offersImage(pasteboard) {
            do {
                result.attachments = [try importImage(from: pasteboard)]
            } catch {
                result.notices.append("Couldn't attach image")
            }
            return result
        }

        guard includingText, let raw = pasteboard.string(forType: .string), !raw.isEmpty else {
            return result
        }
        let text = normalizedLineEndings(raw)
        guard ComposerPrompt.shouldCollapsePastedText(text) else {
            result.text = text
            return result
        }
        do {
            result.attachments = [try importPastedText(text)]
        } catch {
            // Keep the user's text rather than lose it when the file cannot be written.
            result.text = text
            result.notices.append("Couldn't save pasted text as a file")
        }
        return result
    }

    /// Deletes screenshots and pasted-text files this app wrote into its attachments directory more than
    /// `olderThanDays` days ago. Only regular files directly inside that directory are considered; the user's
    /// original files live elsewhere and are never touched.
    static func pruneOldFiles(olderThanDays: Int = 7) {
        guard olderThanDays > 0 else { return }
        let cutoff = Date().addingTimeInterval(-Double(olderThanDays) * 86_400)
        ComposerAttachmentFiles.prune(directory: directoryURL, olderThan: cutoff)
    }

    // MARK: Pasteboard inspection

    @MainActor
    static func offersFileURLs(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    }

    @MainActor
    static func fileURLs(on pasteboard: NSPasteboard) -> [URL] {
        let objects = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        return (objects as? [URL]) ?? []
    }

    /// True when an item carries image data that is not just the rendered preview of a rich text selection.
    @MainActor
    static func offersImage(_ pasteboard: NSPasteboard) -> Bool {
        guard let items = pasteboard.pasteboardItems else { return false }
        return items.contains { item in
            let types = item.types
            guard types.contains(where: { UTType($0.rawValue)?.conforms(to: .image) == true }) else {
                return false
            }
            // A text selection copied from a spreadsheet or a slide carries a picture of
            // itself, in whatever order the app lists its types. It is still text.
            let isText = types.contains(.string)
                && (types.contains(.html) || types.contains(.rtf) || types.contains(.rtfd))
            return !isText
        }
    }

    static func normalizedLineEndings(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    // MARK: Images

    @MainActor
    private static func importImage(from pasteboard: NSPasteboard) throws -> ComposerAttachment {
        // Screenshots arrive as PNG; keep those bytes as they are.
        if let png = pasteboard.data(forType: .png) {
            return try storeImage(png: png)
        }
        if let tiff = pasteboard.data(forType: .tiff),
           let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            return try storeImage(png: png)
        }
        guard let image = NSImage(pasteboard: pasteboard) else {
            throw ComposerAttachmentError.unreadableImage
        }
        return try importImage(image)
    }

    private static func storeImage(png: Data) throws -> ComposerAttachment {
        let url = try ComposerAttachmentFiles.write(
            png,
            fileName: ComposerAttachmentFiles.fileName(prefix: "pasted-image", fileExtension: "png"),
            in: directoryURL
        )
        return ComposerAttachment(kind: .image, path: url.path, displayName: "Pasted image",
                                  fileRevision: SelectedAttachmentPreview.revision(at: url.path))
    }

    @MainActor
    private static func pngData(from image: NSImage) throws -> Data {
        // Use the largest bitmap as it is: rendering at the image's point size would halve a Retina screenshot.
        let bitmaps = image.representations.compactMap { $0 as? NSBitmapImageRep }
        if let best = bitmaps.max(by: { $0.pixelsWide * $0.pixelsHigh < $1.pixelsWide * $1.pixelsHigh }),
           let png = best.representation(using: .png, properties: [:]) {
            return png
        }
        if let tiff = image.tiffRepresentation,
           let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            return png
        }
        throw ComposerAttachmentError.unreadableImage
    }
}

// MARK: - Text Metrics (separate sizing layout pass)

/// Measures prompt text with its own TextKit 1 stack, so the composer's height never depends on reading
/// the live text view's layout in the middle of an edit.
@MainActor
enum VaporComposerMetrics {
    static let fontSize: CGFloat = 12.5
    /// Tallest the text area grows before it scrolls inside itself.
    static let maxTextHeight: CGFloat = 160
    /// Room either side of the text so the caret at the start of a line is never clipped by the scroll view.
    /// The live and the sizing container share it, so both wrap at the same column.
    static let lineFragmentPadding: CGFloat = 2

    static var font: NSFont {
        NSFont(name: VaporAppearanceModel.shared.sourceFontName, size: fontSize)
            ?? .monospacedSystemFont(ofSize: fontSize, weight: .regular)
    }

    private static let sizingStorage = NSTextStorage()
    private static let sizingLayout: NSLayoutManager = {
        let layout = NSLayoutManager()
        // Only the sizing pass uses this stack. Leave offscreen paragraphs for a full measurement.
        layout.backgroundLayoutEnabled = false
        layout.allowsNonContiguousLayout = true
        return layout
    }()
    private static let sizingContainer: NSTextContainer = {
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = lineFragmentPadding
        sizingStorage.addLayoutManager(sizingLayout)
        sizingLayout.addTextContainer(container)
        return container
    }()
    private static var cached: (text: String, width: CGFloat, fontName: String, height: CGFloat, complete: Bool)?

    /// Height of one line of prompt text.
    static var lineHeight: CGFloat {
        ceil(sizingLayout.defaultLineHeight(for: font))
    }

    /// Measures every line, even past the viewport.
    static func contentHeight(for text: String, width: CGFloat) -> CGFloat {
        measure(text, width: width, capped: false)
    }

    /// Grow one wrapped line at a time until the text area scrolls.
    static func height(for text: String, width: CGFloat) -> CGFloat {
        min(measure(text, width: width, capped: true), maxTextHeight)
    }

    private static func measure(_ text: String, width: CGFloat, capped: Bool) -> CGFloat {
        let font = font
        let oneLine = ceil(sizingLayout.defaultLineHeight(for: font))
        guard !text.isEmpty, width > lineFragmentPadding * 2 + 1 else { return oneLine }
        if let cached, cached.width == width, cached.fontName == font.fontName, cached.text == text {
            if capped || cached.complete { return cached.height }
        } else {
            sizingStorage.setAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
        }
        // Up to about 1K UTF-16 units, an extra pass on a draft that fits costs
        // more than measuring it once. Allow taller fallback glyphs to cross
        // the cutoff and accept the limited layout only if it reaches it.
        if capped && sizingStorage.length > 1_024 {
            sizingContainer.containerSize = NSSize(width: width, height: maxTextHeight + 2 * oneLine)
            sizingLayout.ensureLayout(for: sizingContainer)
            if sizingLayout.usedRect(for: sizingContainer).height >= maxTextHeight {
                cached = (text, width, font.fontName, maxTextHeight, false)
                return maxTextHeight
            }
        }
        // Include the caret line after a trailing break, even when the text fits.
        sizingContainer.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        sizingLayout.ensureLayout(for: sizingContainer)
        let height = max(oneLine, ceil(sizingLayout.usedRect(for: sizingContainer).height))
        cached = (text, width, font.fontName, height, true)
        return height
    }
}

// MARK: - Dictation bridge

/// What a composer needs from the speech control: its state, the text waiting to be
/// inserted, and where to report presses, typing, and insertions.
struct ComposerSpeech {
    var draft: CurrentPromptDraft?
    /// Identifies the composer to the store. The coordinator reads it once, when the view is made.
    var composerID = UUID()
    var control = SpeechControl()
    var insertion: SpeechInsertionRequest?
    /// The composer that holds the recording's anchor.
    var ownerID: UUID?
    /// The caption: the newest words while listening.
    var caption = ""
    var levels: [Float] = []
    var onToggle: (UUID) -> Void = { _ in }
    var onHoldBegan: (UUID) -> Void = { _ in }
    var onHoldEnded: (Bool) -> Void = { _ in }
    var onTyped: () -> Void = {}
    var onFocus: (UUID) -> Void = { _ in }
    /// The composer's window lost the keyboard or the view left it.
    var onFocusLost: () -> Void = {}
    var onInserted: (UUID) -> Void = { _ in }
    /// The words are in the text. Called at once; `onInserted` follows.
    var onApplied: (UUID) -> Void = { _ in }
    /// The composer is on screen. The closure reads its window for the owner check.
    var onRegister: (UUID, @escaping @MainActor () -> SpeechOwnerWindow) -> UUID? = { _, _ in nil }
    /// The composer left the screen.
    var onUnregister: (UUID, UUID) -> Void = { _, _ in }
}

/// Puts spoken text into a composer's text view: tracks the anchor through edits, waits for
/// an input method to commit, and applies each insertion as one undo step named Dictation.
@MainActor
final class ComposerSpeechInserter {
    private(set) var anchor: SpeechAnchor?
    private var appliedInsertion: UUID?
    /// True while spoken text is applied, so the anchor ignores that edit.
    private(set) var isInserting = false
    var insertingID: UUID? { isInserting ? appliedInsertion : nil }

    /// Listening starts, or resumes, from the caret or selection as it is.
    func listeningBegan(in textView: NSTextView) {
        let selection = textView.selectedRange()
        anchor = SpeechAnchor(selection: SpeechTextRange(location: selection.location, length: selection.length))
    }

    func follow(edit range: NSRange, replacement: String) {
        guard !isInserting else { return }
        anchor?.follow(
            edit: SpeechTextRange(location: range.location, length: range.length),
            replacementLength: (replacement as NSString).length
        )
    }

    func textReplaced(newLength: Int) {
        anchor?.textReplaced(newLength: newLength)
    }

    func clear() {
        anchor = nil
    }

    /// Applies `request` once. Returns false while an input method composes, so the caller
    /// tries again when it commits.
    @discardableResult
    func apply(_ request: SpeechInsertionRequest, to textView: NSTextView, undoManager: UndoManager?) -> Bool {
        guard request.id != appliedInsertion else { return true }
        let selected = textView.selectedRange()
        let selection = SpeechTextRange(location: selected.location, length: selected.length)
        let marked = textView.hasMarkedText() ? textView.markedRange() : nil
        let plan = SpeechInsertion.plan(
            text: textView.string,
            anchor: anchor ?? SpeechAnchor(selection: selection),
            transcript: request.text,
            selection: selection,
            markedRange: marked.map { SpeechTextRange(location: $0.location, length: $0.length) },
            movesCaret: request.movesCaret
        )
        if plan == .waitForComposition { return false }
        // Marked first: inserting changes the text, which calls back into the caller.
        appliedInsertion = request.id
        guard case .replace(let edit, let caret) = plan else { return true }
        let range = NSRange(location: edit.range.location, length: edit.range.length)
        isInserting = true
        textView.breakUndoCoalescing()
        undoManager?.beginUndoGrouping()
        textView.insertText(edit.replacement, replacementRange: range)
        undoManager?.setActionName("Dictation")
        undoManager?.endUndoGrouping()
        textView.breakUndoCoalescing()
        isInserting = false
        let length = (textView.string as NSString).length
        textView.setSelectedRange(NSRange(location: min(caret, length), length: 0))
        anchor = SpeechAnchor(selection: SpeechTextRange(location: min(caret, length)))
        return true
    }
}

// MARK: - Prompt Text View

enum DictationHoldEvent: Equatable {
    case began
    case ended(submit: Bool)
}

/// Right Option is also how people type ⌥⌫ and ⌥ arrows, so pressing it only arms dictation.
/// The microphone starts once the key has been held alone for `activationDelay`.
struct DictationKeyHold {
    static let activationDelay: Duration = .milliseconds(350)

    /// Down and alone, microphone not yet started.
    private(set) var armed = false
    /// Listening.
    private(set) var held = false
    private var submit = false

    mutating func optionChanged(key: UInt16, flags: NSEvent.ModifierFlags) -> DictationHoldEvent? {
        guard key == 61 else {
            armed = false
            return nil
        }
        if held { return end() }
        if armed {
            armed = false
            return nil
        }
        armed = flags.contains(.option) && flags.intersection([.command, .control, .shift]).isEmpty
        return nil
    }

    mutating func activate() -> DictationHoldEvent? {
        guard armed else { return nil }
        armed = false
        held = true
        return .began
    }

    mutating func requestSubmit() -> Bool {
        guard held else { return false }
        submit = true
        return true
    }

    mutating func end(cancelSubmission: Bool = false) -> DictationHoldEvent? {
        armed = false
        guard held else { return nil }
        let shouldSubmit = submit && !cancelSubmission
        held = false
        submit = false
        return .ended(submit: shouldSubmit)
    }
}

/// Plain-text prompt editor for the floating panel. The app has no main menu, so the editing key
/// equivalents (⌘V/⌘C/⌘X/⌘A/⌘Z/⌘⇧Z) and ⌘↩ are handled here.
final class VaporComposerTextView: NSTextView {
    var placeholder = "" {
        didSet {
            guard oldValue != placeholder else { return }
            setAccessibilityPlaceholderValue(placeholder)
            needsDisplay = true
        }
    }

    /// After Tab, Command-Return belongs to the same prompt as its Send
    /// button. During a transition there may be no unique editor.
    static func submit(in window: NSWindow?, onDevice: Bool = false) {
        var prompt: VaporComposerTextView?
        func visit(_ view: NSView) -> Bool {
            if view.isHidden || view.alphaValue == 0 { return true }
            if let editor = view as? VaporComposerTextView {
                guard !editor.visibleRect.isEmpty else { return true }
                guard prompt == nil else { return false }
                prompt = editor
                return true
            }
            for child in view.subviews where !visit(child) { return false }
            return true
        }
        guard let root = window?.contentView, visit(root), let prompt,
              prompt.destination == (onDevice ? .onDevice : .dispatch),
              prompt.isEditable, !prompt.hasMarkedText() else { return }
        prompt.onSubmit?()
    }

    var onSubmit: (() -> Void)?
    /// Only a focused reply can target an existing turn. A window-wide
    /// shortcut must never reinterpret it as a new prompt or a local chat.
    enum Destination { case dispatch, onDevice, sessionReply }
    var destination = Destination.dispatch
    var isSessionReply: Bool { destination == .sessionReply }
    /// Neither offline chat nor a PTY reply accepts file attachments.
    var isTextOnly: Bool { destination != .dispatch }
    var onFocusChange: ((Bool) -> Void)?
    var onAttach: (@MainActor @Sendable ([ComposerAttachment]) -> Void)?
    var onNotice: ((String) -> Void)?
    var onDropTargetChange: ((Bool) -> Void)?
    var onMoveToWindow: (() -> Void)?
    var onRightOptionHoldChange: ((DictationHoldEvent) -> Void)?
    /// Command-Shift-C or the Dictate menu item while this composer has the keyboard.
    var onSpeechToggle: (() -> Void)?
    /// A key that changes the text: typing pauses listening.
    var onSpeechTyped: (() -> Void)?
    /// The window lost the keyboard or the view left it.
    var onSpeechFocusLost: (() -> Void)?
    /// The Dictate menu item's title for the current state.
    var speechMenuTitle = SpeechControlWords.menuTitle(SpeechControl())
    private var dictationHold = DictationKeyHold()
    private var dictationArming: Task<Void, Never>?

    private enum AttachmentDrag {
        case files
        case promises
        case image
    }

    private var activeAttachmentDrag: AttachmentDrag?
    private var isDropTargeted = false {
        didSet {
            guard oldValue != isDropTargeted else { return }
            onDropTargetChange?(isDropTargeted)
        }
    }

    private static let attachmentDragTypes: [NSPasteboard.PasteboardType] =
        [.fileURL, .png, .tiff] + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }

    private static let promiseQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        return queue
    }()

    func configureForComposer() {
        let font = VaporComposerMetrics.font
        let ink = NSColor(VaporTheme.ink)
        let accent = NSColor(VaporTheme.accent)

        isRichText = false
        importsGraphics = false
        allowsUndo = true
        drawsBackground = false
        backgroundColor = .clear
        textContainerInset = .zero
        focusRingType = .none
        self.font = font
        textColor = ink
        insertionPointColor = accent
        selectedTextAttributes = [.backgroundColor: accent.withAlphaComponent(0.34)]
        typingAttributes = [.font: font, .foregroundColor: ink]

        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        isAutomaticTextCompletionEnabled = false
        smartInsertDeleteEnabled = false
        displaysLinkToolTips = false
        usesFindBar = false
        isIncrementalSearchingEnabled = false
        usesFontPanel = false
        usesRuler = false
        usesInspectorBar = false
        allowsDocumentBackgroundColorChange = false
        inlinePredictionType = .no
        if #available(macOS 15.0, *) {
            writingToolsBehavior = .none
        }

        setAccessibilityIdentifier("vapor.dispatch.input")
        setAccessibilityLabel("Prompt")
        registerForDraggedTypes(acceptableDragTypes)
    }

    // MARK: Keys

    private static let commandModifiers: NSEvent.ModifierFlags = [.command, .control, .option, .shift]

    private static func isReturn(_ event: NSEvent) -> Bool {
        event.keyCode == 36 || event.keyCode == 76
    }

    /// ⌘↩ and the editing shortcuts an Edit menu would normally route. Returns true when the event was consumed.
    /// Nothing is handled while an input method is composing: the event then belongs to it.
    private func handleCommandKey(_ event: NSEvent) -> Bool {
        // Any other key means Right Option is being used as a modifier, not to talk.
        if event.type == .keyDown, !Self.isReturn(event) || !dictationHold.held { cancelDictationHold() }
        guard event.type == .keyDown, !hasMarkedText() else { return false }
        let flags = event.modifierFlags.intersection(Self.commandModifiers)
        if !isSessionReply, isEditable, ComposerKeys.intent(
            keyCode: event.keyCode,
            characters: (event.characters.flatMap { $0.isEmpty ? nil : $0 } ?? event.charactersIgnoringModifiers) ?? "",
            command: flags.contains(.command),
            shift: flags.contains(.shift),
            option: flags.contains(.option),
            control: flags.contains(.control),
            composerFocused: window?.firstResponder === self,
            hasMarkedText: hasMarkedText()
        ) == .speechToggle {
            onSpeechToggle?()
            return true
        }
        if Self.isReturn(event) {
            if isSessionReply, flags.isEmpty || flags == [.command] {
                if isEditable && !event.isARepeat { onSubmit?() }
                return true
            }
            if isEditable, flags == [.option], dictationHold.requestSubmit() { return true }
            guard flags == [.command] else { return false }
            if isEditable { onSubmit?() }
            return true
        }
        guard flags == [.command] || flags == [.command, .shift] else { return false }
        // `characters` follows layouts that switch to Latin letters while ⌘ is held.
        let typed = event.characters.flatMap { $0.isEmpty ? nil : $0 } ?? event.charactersIgnoringModifiers
        switch (typed?.lowercased(), flags.contains(.shift)) {
        case ("v", false):
            paste(nil)
        case ("c", false):
            copy(nil)
        case ("x", false):
            if isEditable { cut(nil) }
        case ("a", false):
            selectAll(nil)
        case ("z", false):
            if isEditable { undoManager?.undo() }
        case ("z", true):
            if isEditable { undoManager?.redo() }
        default:
            return false
        }
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, handleCommandKey(event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        // A ⌘ key that no key-equivalent pass claimed still arrives here.
        if handleCommandKey(event) {
            return
        }
        // Typing while listening pauses first, so the spoken text goes in before the keystroke.
        let flags = event.modifierFlags
        if isEditable, ComposerKeys.changesText(
            characters: event.characters ?? "",
            command: flags.contains(.command),
            control: flags.contains(.control)
        ) {
            onSpeechTyped?()
        }
        // Return and Shift-Return add a line. While an input method is composing, Return belongs to it.
        if Self.isReturn(event), !hasMarkedText() {
            let flags = event.modifierFlags.intersection(Self.commandModifiers)
            if flags.isEmpty || flags == [.shift] {
                if isEditable { insertNewline(nil) }
                return
            }
        }
        super.keyDown(with: event)
    }

    override func flagsChanged(with event: NSEvent) {
        // Right Option (`keyCode == 61`) hold-to-speak live dictation inside floating panel & main window.
        if !isSessionReply, isEditable || dictationHold.held {
            dictationArming?.cancel()
            if let transition = dictationHold.optionChanged(key: event.keyCode, flags: event.modifierFlags) {
                onRightOptionHoldChange?(transition)
            }
            if dictationHold.armed {
                dictationArming = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: DictationKeyHold.activationDelay)
                    guard !Task.isCancelled, let self, let transition = self.dictationHold.activate() else { return }
                    self.onRightOptionHoldChange?(transition)
                }
            }
        }
        super.flagsChanged(with: event)
    }

    // MARK: Dictation

    /// The Dictate menu item reaches the composer through the responder chain, so it acts
    /// only while a composer has the keyboard.
    @objc func toggleSpeech(_ sender: Any?) {
        guard isEditable, !isSessionReply else { return }
        onSpeechToggle?()
    }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(toggleSpeech(_:)) {
            menuItem.title = speechMenuTitle
            return isEditable && !isSessionReply
        }
        return super.validateMenuItem(menuItem)
    }

    /// Tab moves keyboard focus instead of typing a tab character.
    override func insertTab(_ sender: Any?) {
        window?.selectNextKeyView(self)
    }

    override func insertBacktab(_ sender: Any?) {
        window?.selectPreviousKeyView(self)
    }

    /// Escape would otherwise reach `complete(_:)` and open the stock completion list.
    override func complete(_ sender: Any?) {}

    /// No stock context menu in Vapor surfaces.
    override func menu(for event: NSEvent) -> NSMenu? {
        nil
    }

    // MARK: Paste

    override func paste(_ sender: Any?) {
        guard isEditable, !hasMarkedText() else { return }
        if isTextOnly {
            pasteTextOnly(from: .general)
            return
        }
        deliver(ComposerAttachmentStore.contents(of: .general))
    }

    func pasteTextOnly(from pasteboard: NSPasteboard) {
        guard isEditable, !hasMarkedText(), isTextOnly else { return }
        if let text = pasteboard.string(forType: .string) { insertPlainText(text) }
        else { onNotice?("Paste text into this chat. Files and images stay out of the prompt.") }
    }

    override func pasteAsPlainText(_ sender: Any?) {
        paste(sender)
    }

    override func pasteAsRichText(_ sender: Any?) {
        paste(sender)
    }

    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        [.string]
    }

    private func deliver(_ contents: ComposerPasteboardContents) {
        if !contents.attachments.isEmpty {
            onAttach?(contents.attachments)
        }
        if let text = contents.text {
            insertPlainText(text)
        }
        if let notice = contents.notices.first {
            onNotice?(notice)
        }
    }

    private func insertPlainText(_ text: String) {
        guard isEditable, !hasMarkedText(), !text.isEmpty else { return }
        // The text input entry point keeps undo, the delegate and caret scrolling in step.
        insertText(ComposerAttachmentStore.normalizedLineEndings(text), replacementRange: selectedRange())
    }

    // MARK: Drag and drop

    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        isTextOnly ? [.string] : Self.attachmentDragTypes + [.string]
    }

    private func attachmentDrag(for pasteboard: NSPasteboard) -> AttachmentDrag? {
        guard isEditable, !isTextOnly else { return nil }
        if ComposerAttachmentStore.offersFileURLs(pasteboard) {
            return .files
        }
        if pasteboard.canReadObject(forClasses: [NSFilePromiseReceiver.self], options: nil) {
            return .promises
        }
        if ComposerAttachmentStore.offersImage(pasteboard) {
            return .image
        }
        return nil
    }

    private func dropOperation(for sender: NSDraggingInfo) -> NSDragOperation {
        let mask = sender.draggingSourceOperationMask
        if mask.contains(.copy) { return .copy }
        if mask.contains(.link) { return .link }
        if mask.contains(.generic) { return .generic }
        return []
    }

    private func endAttachmentDrag() {
        activeAttachmentDrag = nil
        isDropTargeted = false
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        activeAttachmentDrag = attachmentDrag(for: sender.draggingPasteboard)
        guard activeAttachmentDrag != nil else {
            // Plain text: the text view shows the insertion point and inserts at the drop location.
            return super.draggingEntered(sender)
        }
        let operation = dropOperation(for: sender)
        isDropTargeted = !operation.isEmpty
        return operation
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard activeAttachmentDrag != nil else {
            return super.draggingUpdated(sender)
        }
        return dropOperation(for: sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        if activeAttachmentDrag == nil {
            super.draggingExited(sender)
        }
        endAttachmentDrag()
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard activeAttachmentDrag != nil else {
            return super.prepareForDragOperation(sender)
        }
        return isEditable
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let drag = activeAttachmentDrag else {
            return super.performDragOperation(sender)
        }
        // The drag stays ours until it concludes or ends, so the text view never finishes a drag it did not start.
        defer { isDropTargeted = false }
        let pasteboard = sender.draggingPasteboard
        switch drag {
        case .files, .image:
            let contents = ComposerAttachmentStore.contents(of: pasteboard, includingText: false)
            deliver(contents)
            return !contents.attachments.isEmpty
        case .promises:
            return receivePromisedFiles(from: pasteboard)
        }
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        if activeAttachmentDrag == nil {
            super.concludeDragOperation(sender)
        }
        endAttachmentDrag()
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        // Optional in the dragging protocol: only forward where NSTextView implements it.
        if activeAttachmentDrag == nil,
           NSTextView.instancesRespond(to: #selector(NSDraggingDestination.draggingEnded(_:))) {
            super.draggingEnded(sender)
        }
        endAttachmentDrag()
    }

    /// Mail, Photos and browsers promise a file instead of naming one; it is written into the attachments directory.
    private func receivePromisedFiles(from pasteboard: NSPasteboard) -> Bool {
        let objects = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil)
        guard let receivers = objects as? [NSFilePromiseReceiver], !receivers.isEmpty else {
            return false
        }
        let directory = ComposerAttachmentStore.directoryURL
        do {
            try ComposerAttachmentFiles.ensureDirectory(directory)
        } catch {
            onNotice?("Couldn't attach dropped file")
            return false
        }
        // Capture the binding at drop time, before the editor can change documents.
        let attach = onAttach
        for receiver in receivers {
            receiver.receivePromisedFiles(atDestination: directory, options: [:], operationQueue: Self.promiseQueue) { @Sendable [weak self] url, error in
                let failed = error != nil
                Task { @MainActor [weak self] in
                    guard let self, self.onAttach != nil else { return }
                    if failed {
                        self.onNotice?("Couldn't attach dropped file")
                    } else {
                        // The sending app may keep the original's dates; count the file
                        // as new from now so the weekly clean-up leaves it alone.
                        try? FileManager.default.setAttributes(
                            [.modificationDate: Date()],
                            ofItemAtPath: url.path
                        )
                        let imported = ComposerAttachmentStore.importFiles([url])
                        if !imported.attachments.isEmpty { attach?(imported.attachments) }
                    }
                }
            }
        }
        return true
    }

    // MARK: Focus

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { onFocusChange?(true) }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { cancelDictationHold(); onFocusChange?(false) }
        return resigned
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(windowResignedKey), name: NSWindow.didResignKeyNotification, object: window)
            onMoveToWindow?()
        } else {
            windowResignedKey()
        }
    }

    @objc private func windowResignedKey() {
        cancelDictationHold()
        onSpeechFocusLost?()
    }

    @objc func cancelDictationHold() {
        dictationArming?.cancel()
        if let transition = dictationHold.end(cancelSubmission: true) { onRightOptionHoldChange?(transition) }
    }

    // MARK: Placeholder

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty else { return }
        let origin = textContainerOrigin
        let padding = textContainer?.lineFragmentPadding ?? 0
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let rect = NSRect(
            x: origin.x + padding,
            y: origin.y,
            width: max(0, bounds.width - origin.x - padding * 2),
            height: VaporComposerMetrics.lineHeight
        )
        (placeholder as NSString).draw(
            in: rect,
            withAttributes: [
                .font: font ?? VaporComposerMetrics.font,
                .foregroundColor: NSColor(VaporTheme.inkMuted),
                .paragraphStyle: style,
            ]
        )
    }
}

// MARK: - Self-Scrolling Container

/// Layer-backed scroll view around the prompt text view. SwiftUI sizes it to the measured text height
/// (up to `VaporComposerMetrics.maxTextHeight`); past that the text scrolls here under the matte overlay scroller.
final class VaporComposerScrollView: VaporOverlayScrollView {
    let composerTextView: VaporComposerTextView
    /// The text storage owns the layout manager, container and text view, so it is kept alive here.
    private let composerStorage: NSTextStorage
    /// The scroll bar reaches the box edge. Text wraps at the controls' inset.
    var trailingInset: CGFloat = 0 {
        didSet { if oldValue != trailingInset { needsLayout = true } }
    }
    /// Report the width where the editor wraps, including after a resize.
    var onWidthChange: ((CGFloat) -> Void)?
    private var lastEditorSize = NSSize(width: -1, height: -1)
    private var wheel = ComposerWheelGesture()

    init() {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = VaporComposerMetrics.lineFragmentPadding
        container.widthTracksTextView = true
        storage.addLayoutManager(layoutManager)
        layoutManager.addTextContainer(container)
        composerStorage = storage
        composerTextView = VaporComposerTextView(frame: .zero, textContainer: container)
        super.init(frame: .zero)

        focusRingType = .none
        verticalScrollElasticity = .none

        composerTextView.minSize = .zero
        composerTextView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        composerTextView.isVerticallyResizable = true
        composerTextView.isHorizontallyResizable = false
        composerTextView.autoresizingMask = []
        composerTextView.configureForComposer()
        documentView = composerTextView
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private var contentFits: Bool {
        composerTextView.frame.height <= contentView.bounds.height + 0.5
    }

    override func layout() {
        super.layout()
        let clipSize = contentView.bounds.size
        let width = max(0, clipSize.width - trailingInset)
        if abs(composerTextView.frame.width - width) > 0.01 {
            composerTextView.setFrameSize(NSSize(width: width, height: composerTextView.frame.height))
        }
        // The text view fills the viewport, so a click anywhere in the box places the caret.
        if abs(composerTextView.minSize.height - clipSize.height) > 0.01 {
            composerTextView.minSize = NSSize(width: 0, height: clipSize.height)
            composerTextView.sizeToFit()
        }
        let size = NSSize(width: width, height: clipSize.height)
        guard size != lastEditorSize else { return }
        let widthChanged = abs(width - lastEditorSize.width) > 0.01
        lastEditorSize = size
        settleScrollPosition()
        if widthChanged {
            // Layout can run inside a SwiftUI update. Drop superseded widths on the next turn.
            Task { @MainActor [weak self] in
                guard let self, lastEditorSize.width == width else { return }
                onWidthChange?(width)
            }
        }
    }

    /// Keeps the caret in view after the box or its text changes size, and rests at the top when everything fits.
    func settleScrollPosition() {
        if contentFits {
            verticalScrollElasticity = .none
            if contentView.bounds.origin.y != 0 {
                contentView.scroll(to: .zero)
                reflectScrolledClipView(contentView)
            }
        } else {
            verticalScrollElasticity = .allowed
            composerTextView.scrollRangeToVisible(composerTextView.selectedRange())
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let page = superview?.enclosingScrollView
        let bounds = contentView.bounds
        if wheel.routeToPage(delta: event.scrollingDeltaY, phase: event.phase, momentum: event.momentumPhase,
                             top: bounds.minY, maximum: composerTextView.frame.height - bounds.height,
                             nested: page != nil) {
            (page ?? nextResponder)?.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }
}

/// Decide once per gesture. A new outward swipe at an edge can continue
/// through the surrounding page without handing it the editor's momentum.
struct ComposerWheelGesture {
    private var followsPage: Bool?

    mutating func routeToPage(delta: CGFloat, phase: NSEvent.Phase, momentum: NSEvent.Phase,
                              top: CGFloat, maximum: CGFloat, nested: Bool) -> Bool {
        let wheel = phase.isEmpty && momentum.isEmpty
        if wheel || phase.contains(.mayBegin) || phase.contains(.began) { followsPage = nil }
        defer {
            if wheel || phase.contains(.cancelled) || momentum.contains(.ended) || momentum.contains(.cancelled) {
                followsPage = nil
            }
        }
        if let followsPage { return followsPage }
        let atEdge = (delta > 0 && top <= 0.5) || (delta < 0 && top >= maximum - 0.5)
        let page = maximum <= 0.5 || (nested && atEdge)
        if delta != 0 { followsPage = page }
        return page
    }
}

// MARK: - SwiftUI Bridge

struct VaporComposerTextArea: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var isEnabled: Bool
    var focusRequest: Int
    var takeFocus: (Int) -> Bool = { _ in true }
    var onFocusChange: (Bool) -> Void
    var onSubmit: () -> Void
    var onAttach: @MainActor @Sendable ([ComposerAttachment]) -> Void
    var onNotice: (String) -> Void
    var onWidthChange: (CGFloat) -> Void
    var onDropTargetChange: (Bool) -> Void
    var onRightOptionHoldChange: (DictationHoldEvent) -> Void = { _ in }
    var beforeReplacingDraft: () -> Void = {}
    var speech = ComposerSpeech()
    var trailingInset: CGFloat = 0
    var destination = VaporComposerTextView.Destination.dispatch
    var localInputLabel = "Message on this Mac"

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> VaporComposerScrollView {
        let scrollView = VaporComposerScrollView()
        let coordinator = context.coordinator
        let textView = scrollView.composerTextView

        textView.destination = destination
        if textView.isTextOnly {
            textView.registerForDraggedTypes(textView.acceptableDragTypes)
            textView.setAccessibilityIdentifier(textView.isSessionReply ? "vapor.session.input.text" : "vapor.local.input")
            if !textView.isSessionReply { textView.setAccessibilityLabel(localInputLabel) }
        }
        textView.delegate = coordinator
        textView.string = text
        textView.onNotice = { [weak coordinator] message in
            coordinator?.parent.onNotice(message)
        }
        textView.onDropTargetChange = { [weak coordinator] targeted in
            coordinator?.parent.onDropTargetChange(targeted)
        }
        textView.onRightOptionHoldChange = { [weak coordinator] held in
            guard let coordinator else { return }
            switch held {
            case .began: coordinator.parent.speech.onHoldBegan(coordinator.composerID)
            case .ended(let send): coordinator.parent.speech.onHoldEnded(send)
            }
            coordinator.parent.onRightOptionHoldChange(held)
        }
        textView.onSpeechToggle = { [weak coordinator] in
            guard let coordinator else { return }
            coordinator.parent.speech.onToggle(coordinator.composerID)
        }
        textView.onSpeechTyped = { [weak coordinator] in
            coordinator?.parent.speech.onTyped()
        }
        textView.onSpeechFocusLost = { [weak coordinator] in
            coordinator?.parent.speech.onFocusLost()
        }
        textView.onFocusChange = { [weak coordinator] focused in
            // First responder changes can happen inside a SwiftUI update (view removal, programmatic focus).
            Task { @MainActor [weak coordinator] in
                guard let coordinator else { return }
                if focused { coordinator.parent.speech.onFocus(coordinator.composerID) }
                coordinator.parent.onFocusChange(focused)
            }
        }
        textView.onMoveToWindow = { [weak coordinator, weak textView] in
            guard let coordinator, let textView else { return }
            coordinator.applyPendingFocus(to: textView)
        }
        scrollView.onWidthChange = { [weak coordinator] width in
            coordinator?.parent.onWidthChange(width)
        }

        coordinator.scrollView = scrollView
        coordinator.speechRegistration = speech.onRegister(coordinator.composerID) { [weak textView] in
            SpeechOwnerWindow(textView?.window)
        }
        coordinator.update(scrollView)
        return scrollView
    }

    func updateNSView(_ nsView: VaporComposerScrollView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.update(nsView)
    }

    static func dismantleNSView(_ nsView: VaporComposerScrollView, coordinator: Coordinator) {
        coordinator.shimmer.clear()
        coordinator.parent.speech.draft?.compositionChanged(coordinator.composerID, active: false)
        let textView = nsView.composerTextView
        textView.delegate = nil
        textView.onSubmit = nil
        textView.onAttach = nil
        textView.onNotice = nil
        textView.onDropTargetChange = nil
        textView.cancelDictationHold()
        textView.onRightOptionHoldChange = nil
        textView.onSpeechToggle = nil
        textView.onSpeechTyped = nil
        textView.onSpeechFocusLost = nil
        // Unregister at once: a recording this composer owns pauses before the view goes.
        if let token = coordinator.speechRegistration {
            coordinator.speechRegistration = nil
            coordinator.parent.speech.onUnregister(coordinator.composerID, token)
        }
        textView.onFocusChange = nil
        textView.onMoveToWindow = nil
        nsView.onWidthChange = nil
        coordinator.scrollView = nil
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: VaporComposerTextArea
        weak var scrollView: VaporComposerScrollView?
        /// The composer's own undo stack, so ⌘Z never reaches into the rest of the panel.
        private lazy var composerUndoManager = PromptEditorUndo.Manager { [weak self] in
            guard let self, let scroll = self.scrollView else { return true }
            guard !scroll.composerTextView.hasMarkedText() else { return false }
            if self.parent.speech.draft != nil { self.updateText(in: scroll) }
            return true
        }
        private let promptUndo = PromptEditorUndo()
        let shimmer = TranscriptShimmer()
        private var pendingEdit: NSRange?
        private var handledFocusRequest = 0
        private var wantsFocus = false
        private var hadFocusWhenDisabled = false
        /// Identifies this composer to the store, which inserts spoken text only in the
        /// composer that owns the recording.
        let composerID: UUID
        var speechRegistration: UUID?
        private let inserter = ComposerSpeechInserter()
        private var lastSpeechPhase: SpeechPhase = .idle

        init(_ parent: VaporComposerTextArea) {
            self.parent = parent
            composerID = parent.speech.composerID
        }

        func update(_ scrollView: VaporComposerScrollView) {
            scrollView.trailingInset = parent.trailingInset
            let textView = scrollView.composerTextView
            // A queued Return belongs to the destination visible at that update.
            textView.onSubmit = { [weak self, submit = parent.onSubmit] in
                guard self?.scrollView != nil else { return }
                submit()
            }
            textView.onAttach = parent.onAttach
            if textView.isSessionReply, textView.placeholder != parent.placeholder {
                textView.setAccessibilityLabel(parent.placeholder)
            }
            textView.placeholder = parent.placeholder

            if textView.isEditable != parent.isEnabled {
                textView.isEditable = parent.isEnabled
                textView.isSelectable = parent.isEnabled
                textView.alphaValue = parent.isEnabled ? 1 : 0.45
                if !parent.isEnabled {
                    Task { @MainActor [weak self, weak textView] in
                        guard let textView, let window = textView.window, window.firstResponder === textView else { return }
                        window.makeFirstResponder(nil)
                        // The connection dropped under the cursor; put the cursor back
                        // when it returns.
                        self?.hadFocusWhenDisabled = true
                    }
                } else if hadFocusWhenDisabled {
                    hadFocusWhenDisabled = false
                    Task { @MainActor [weak textView] in
                        // Only if nothing else took the keyboard in the meantime.
                        guard let textView, let window = textView.window, window.firstResponder === window else { return }
                        window.makeFirstResponder(textView)
                    }
                }
            }

            updateText(in: scrollView)
            updateSpeech(textView)
            shimmer.update(parent.speech.draft?.transcriptChange, in: textView)

            if parent.focusRequest != handledFocusRequest {
                handledFocusRequest = parent.focusRequest
                wantsFocus = true
            }
            applyPendingFocus(to: textView)
        }

        /// Plain replacements in an empty NSTextStorage have no attributes to inherit.
        /// Give a restored draft and the next keystroke the same ink and font.
        private func replaceText(_ text: String, selection: NSRange, in editor: NSTextView) {
            guard let storage = editor.textStorage else { return }
            let attributes: [NSAttributedString.Key: Any] = [
                .foregroundColor: NSColor(VaporTheme.ink), .font: VaporComposerMetrics.font,
            ]
            storage.replaceCharacters(in: NSRange(location: 0, length: storage.length),
                                      with: NSAttributedString(string: text, attributes: attributes))
            editor.setSelectedRange(selection)
            if text.isEmpty { editor.typingAttributes = attributes }
        }

        /// A native typing echo must preserve the selection and any open composition.
        private func updateText(in scrollView: VaporComposerScrollView) {
            let textView = scrollView.composerTextView
            guard !textView.hasMarkedText() else { return }
            let face = VaporComposerMetrics.font
            if textView.font != face {
                textView.font = face
                textView.typingAttributes[.font] = face
            }
            let before = PromptEditorUndo.Snapshot(textView.string, selection: textView.selectedRange())
            let draft = parent.speech.draft
            let text = draft?.body.text ?? parent.text
            let outgoing = promptUndo.prepare(before, draft: draft, manager: composerUndoManager)
            guard !SessionIdentity.same(before.text, text) else { return }
            textView.breakUndoCoalescing()
            let previous = outgoing ?? before
            replaceText(text, selection: previous.selection(afterApplying: text), in: textView)
            if let outgoing { registerUndo(outgoing, dictation: draft?.lastDictation, in: textView) }
            textView.needsDisplay = true
            scrollView.settleScrollPosition()
            followReplacement(from: previous, to: text)
        }

        private func registerUndo(_ outgoing: PromptEditorUndo.Snapshot, dictation: UUID?, in textView: NSTextView) {
            textView.breakUndoCoalescing()
            promptUndo.record(outgoing, dictation: dictation, manager: composerUndoManager) { [weak self, weak textView] saved, expected in
                guard let self, let textView, !textView.hasMarkedText() else { return nil }
                let current = PromptEditorUndo.Snapshot(textView.string, selection: textView.selectedRange())
                guard let inverse = self.promptUndo.restore(saved, replacing: expected, editor: current,
                                                           draft: self.parent.speech.draft) else { return nil }
                self.replaceText(saved.text, selection: saved.selection, in: textView)
                if self.parent.speech.draft == nil { self.parent.text = saved.text }
                self.followReplacement(from: inverse, to: saved.text)
                self.scrollView?.settleScrollPosition()
                return inverse
            }
        }

        private func followReplacement(from before: PromptEditorUndo.Snapshot, to text: String) {
            let change = before.change(to: text)
            if let range = Range(change.new, in: text) {
                inserter.follow(edit: change.old, replacement: String(text[range]))
            } else { inserter.textReplaced(newLength: text.utf16.count) }
        }

        /// Focus waits until the view is in a window and editable, then happens outside the SwiftUI update.
        func applyPendingFocus(to textView: VaporComposerTextView) {
            guard wantsFocus, parent.isEnabled, textView.window != nil else { return }
            wantsFocus = false
            let request = parent.focusRequest
            Task { @MainActor [weak self, weak textView] in
                guard let self, let textView, let window = textView.window,
                      self.scrollView?.composerTextView === textView, textView.isEditable,
                      self.parent.focusRequest == request, self.parent.takeFocus(request),
                      window.firstResponder !== textView else { return }
                window.makeFirstResponder(textView)
            }
        }

        func textDidChange(_ notification: Notification) {
            shimmer.clear()
            guard let textView = notification.object as? NSTextView else { return }
            if let draft = parent.speech.draft {
                promptUndo.nativeEdit(textView.string, replacing: pendingEdit, dictation: inserter.insertingID,
                                      in: draft, manager: composerUndoManager)
                if !textView.hasMarkedText(), !SessionIdentity.same(textView.string, draft.body.text) {
                    let before = PromptEditorUndo.Snapshot(textView.string, selection: textView.selectedRange())
                    _ = promptUndo.prepare(before, draft: draft, manager: composerUndoManager)
                    replaceText(draft.body.text, selection: before.selection(afterApplying: draft.body.text), in: textView)
                    followReplacement(from: before, to: draft.body.text)
                }
                draft.compositionChanged(composerID, active: textView.hasMarkedText())
            } else {
                promptUndo.separateTyping()
                if !SessionIdentity.same(parent.text, textView.string) { parent.text = textView.string }
            }
            pendingEdit = nil
            scrollView?.settleScrollPosition()
            // Spoken text waiting for an input method to finish goes in once it has.
            if let composerView = textView as? VaporComposerTextView, !composerView.hasMarkedText() {
                applyInsertion(to: composerView)
            }
        }

        func textView(_ textView: NSTextView, shouldChangeTextIn affectedCharRange: NSRange, replacementString: String?) -> Bool {
            pendingEdit = affectedCharRange
            if let replacementString {
                if !textView.string.isEmpty, affectedCharRange == NSRange(location: 0, length: (textView.string as NSString).length),
                   replacementString != textView.string { parent.beforeReplacingDraft() }
                if !textView.hasMarkedText(), !inserter.isInserting, let draft = parent.speech.draft,
                   let edit = promptUndo.pendingEdit(textView.string, replacing: affectedCharRange, with: replacementString,
                                                     in: draft, manager: composerUndoManager) {
                    pendingEdit = nil
                    shimmer.clear()
                    let previous = PromptEditorUndo.Snapshot(textView.string, selection: textView.selectedRange())
                    textView.breakUndoCoalescing()
                    replaceText(draft.body.text, selection: edit.caret, in: textView)
                    registerUndo(edit.before, dictation: nil, in: textView)
                    followReplacement(from: previous, to: draft.body.text)
                    scrollView?.settleScrollPosition()
                    return false
                }
                inserter.follow(edit: affectedCharRange, replacement: replacementString)
            }
            return true
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            if view.hasMarkedText() {
                parent.speech.draft?.compositionChanged(composerID, active: true)
            } else if let draft = parent.speech.draft, draft.hasMarkedText, view.string == parent.text {
                draft.compositionChanged(composerID, active: false)
            }
        }

        // MARK: Dictation

        private func updateSpeech(_ textView: VaporComposerTextView) {
            let control = parent.speech.control
            textView.speechMenuTitle = SpeechControlWords.menuTitle(control)
            let owns = parent.speech.ownerID == composerID
            let opening: Set<SpeechPhase> = [.arming, .listening]
            // The engine can open the microphone within one update, so arming may never be seen.
            if opening.contains(control.phase), !opening.contains(lastSpeechPhase), owns {
                inserter.listeningBegan(in: textView)
            }
            lastSpeechPhase = control.phase
            applyInsertion(to: textView)
            if control.phase == .idle, parent.speech.insertion == nil {
                inserter.clear()
            }
        }

        /// Inserts the pending spoken text at the anchor as one undo step.
        private func applyInsertion(to textView: VaporComposerTextView) {
            guard let request = parent.speech.insertion, request.composer == composerID else { return }
            guard inserter.apply(request, to: textView, undoManager: composerUndoManager) else { return }
            scrollView?.settleScrollPosition()
            let id = request.id
            parent.speech.onApplied(id)
            let inserted = parent.speech.onInserted
            Task { @MainActor in inserted(id) }
        }

        func undoManager(for view: NSTextView) -> UndoManager? {
            composerUndoManager
        }
    }
}

// MARK: - Attachment Chips

/// How much each chip says. Every chip in the row uses the same size.
private enum ComposerChipSize {
    case full
    case compact
    case icon
}

/// The attachments on one line. Chips shorten together as the line fills: the whole name, then
/// "Image", then the icon alone, and past that a count of the rest. The line never wraps, so the
/// prompt field keeps its height however many files are attached.
private struct ComposerChipRow: View {
    static let height: CGFloat = 20
    /// Icons drawn before the count in the narrowest field, the menu bar panel's.
    private static let narrowIconLimit = 7

    let attachments: [ComposerAttachment]
    let isEnabled: Bool
    let onRemove: (ComposerAttachment) -> Void
    @State private var preview: ComposerAttachment?
    @State private var openedID: String?
    @State private var showingFiles = false
    @FocusState private var focusedID: String?

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row(.full, attachments[...])
            row(.compact, attachments[...])
            row(.icon, attachments[...])
            row(.icon, attachments.prefix(Self.narrowIconLimit))
        }
        .frame(height: Self.height)
        .sheet(isPresented: $showingFiles, onDismiss: { focusedID = openedID; preview = nil }) {
            if let file = preview {
                SelectedAttachmentSheet(attachment: file, back: openedID == "more" ? { preview = nil } : nil,
                                        remove: isEnabled ? { onRemove(file); showingFiles = false } : nil,
                                        close: { showingFiles = false })
                    .id(file.id)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Attachments").font(VaporFont.regular(16))
                        Spacer()
                        Button("Close") { showingFiles = false }.keyboardShortcut(.cancelAction)
                    }.vaporPageMargin()
                    VaporHairline()
                    VaporSmoothScrollView {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(attachments) { file in
                                HStack {
                                    Button(file.displayName) { preview = file }
                                        .lineLimit(1).truncationMode(.middle)
                                        .accessibilityLabel("Preview " + file.displayName)
                                    Spacer()
                                    Button("Remove") { onRemove(file) }.disabled(!isEnabled)
                                        .accessibilityLabel("Remove " + file.displayName)
                                }
                            }
                        }.vaporPageMargin()
                    }
                }
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                .padding(.vertical, VaporPageMargin.regular.rawValue).frame(minWidth: 280, idealWidth: 420, minHeight: 180, idealHeight: 340)
                .background(VaporTheme.fieldBg)
            }
        }
        .onChange(of: attachments) { _, files in
            if files.isEmpty || preview.map({ !files.contains($0) }) == true { showingFiles = false }
        }
    }

    private func row(_ size: ComposerChipSize, _ shown: ArraySlice<ComposerAttachment>) -> some View {
        let hidden = attachments.dropFirst(shown.count)
        return HStack(spacing: 4) {
            ForEach(shown) { attachment in
                ComposerAttachmentChip(attachment: attachment, size: size, isEnabled: isEnabled, focus: $focusedID,
                    onPreview: { openedID = attachment.id; preview = attachment; showingFiles = true },
                    onRemove: { onRemove(attachment) })
            }
            if !hidden.isEmpty {
                Button("+\(hidden.count)") { openedID = "more"; preview = nil; showingFiles = true }
                    .buttonStyle(.plain)
                    .focused($focusedID, equals: "more")
                    .font(VaporFont.regular(10.5))
                    .monospacedDigit()
                    .foregroundStyle(VaporTheme.inkMuted)
                    .padding(.leading, 2)
                    .help("Show all attachments")
                    .accessibilityLabel("Show all attachments, \(hidden.count) more")
            }
        }
        .fixedSize()
    }
}

private struct ComposerAttachmentChip: View {
    let attachment: ComposerAttachment
    let size: ComposerChipSize
    let isEnabled: Bool
    let focus: FocusState<String?>.Binding
    let onPreview: () -> Void
    let onRemove: () -> Void
    @State private var isHovered = false
    @State private var isRemoveHovered = false

    var body: some View {
        Group {
            HStack(spacing: size == .icon ? 0 : 4) {
                Button(action: onPreview) {
                    HStack(spacing: 5) {
                        VaporGlyphIcon(glyph: glyph, size: glyphSize).foregroundStyle(VaporTheme.inkMuted)
                        if size != .icon {
                            CappedWidthLayout(maxWidth: size == .full ? 180 : 84) {
                                Text(size == .full ? attachment.displayName : attachment.compactName)
                                    .font(VaporFont.regular(10.5)).lineLimit(1).truncationMode(.middle)
                            }
                        }
                    }
                    .frame(minWidth: 14, minHeight: ComposerChipRow.height)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focused(focus, equals: attachment.id)
                .help("Preview " + attachment.displayName + "\n" + attachment.path)
                .accessibilityLabel("Preview " + attachment.displayName)
                .accessibilityIdentifier("vapor.dispatch.attachment.preview")
                if size != .icon { removeButton }
            }
            .padding(.leading, size == .icon ? 5 : 6)
            .padding(.trailing, size == .icon ? 5 : 3)
        }
        .frame(height: ComposerChipRow.height)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(VaporTheme.tabActiveBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(isHovered ? VaporTheme.rule : VaporTheme.ruleSubtle, lineWidth: 0.5)
        )
        .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        .onHover { hovering in
            isHovered = hovering
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(kindLabel) attachment: \(attachment.displayName)")
        .accessibilityIdentifier("vapor.dispatch.attachment")
    }

    private var removeButton: some View {
        Button(action: onRemove) {
            VaporGlyphIcon(glyph: .close, size: 9)
                .foregroundStyle(isRemoveHovered ? VaporTheme.ink : VaporTheme.inkMuted)
                .frame(width: 14, height: 14)
                .background(
                    RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                        .fill(isRemoveHovered ? VaporTheme.hoverFill : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .onHover { hovering in
            isRemoveHovered = hovering
        }
        .help("Remove attachment")
        .accessibilityLabel("Remove \(attachment.displayName)")
        .accessibilityIdentifier("vapor.dispatch.attachment.remove")
    }

    private var glyph: VaporGlyph {
        switch attachment.kind {
        case .image: return .image
        case .folder: return .folder
        case .file, .text: return .file
        }
    }

    /// The picture and folder are drawn smaller than the page in the font.
    private var glyphSize: CGFloat {
        switch attachment.kind {
        case .image, .folder: return 15
        case .file, .text: return 11.5
        }
    }

    private var kindLabel: String {
        switch attachment.kind {
        case .image: return "Image"
        case .folder: return "Folder"
        case .file: return "File"
        case .text: return "Pasted text"
        }
    }
}

// MARK: - Composer

/// Multi-line prompt input for the floating panel: grows with its text, pastes and drops files and
/// screenshots as attachment chips, and submits on ⌘↩. The parent draws the field background, the
/// border and the send shortcut.
struct VaporComposer: View {
    var expanded: Bool
    var minimumHeight: CGFloat
    var trailingInset: CGFloat
    @Binding var text: String
    @Binding var attachments: [ComposerAttachment]
    var placeholder: String
    var isEnabled: Bool
    /// Incremented by the parent to request keyboard focus (the panel is shown via a global hotkey).
    /// Any value other than the last one acted on (starting at 0) focuses the text once it is in a window
    /// and enabled, so a composer created after the parent incremented the counter takes focus when it appears.
    var focusRequest: Int
    var takeFocus: (Int) -> Bool = { _ in true }
    var onFocusChange: (Bool) -> Void
    /// ⌘↩ (and ⌘ keypad Enter).
    var onSubmit: () -> Void
    /// User-facing one-line problem, e.g. "Couldn't attach image".
    var onNotice: (String) -> Void
    /// True while a file or image drag is over the composer, for a parent that styles its own container.
    var onDropTargetChange: (Bool) -> Void
    /// Draws the composer's own accent outline while a file or image drag is over it.
    var showsDropHighlight: Bool
    /// The speech control's state and callbacks. The caption shows the newest words while listening.
    var speech: ComposerSpeech
    var beforeReplacingDraft: () -> Void

    @State private var textWidth: CGFloat = 0
    @State private var isTextDropTargeted = false
    @State private var isChipDropTargeted = false

    init(
        text: Binding<String>,
        attachments: Binding<[ComposerAttachment]>,
        placeholder: String,
        isEnabled: Bool,
        focusRequest: Int,
        takeFocus: @escaping (Int) -> Bool = { _ in true },
        onFocusChange: @escaping (Bool) -> Void,
        onSubmit: @escaping () -> Void,
        onNotice: @escaping (String) -> Void,
        expanded: Bool = false,
        minimumHeight: CGFloat = 0,
        trailingInset: CGFloat = 0,
        onDropTargetChange: @escaping (Bool) -> Void = { _ in },
        showsDropHighlight: Bool = true,
        beforeReplacingDraft: @escaping () -> Void = {},
        speech: ComposerSpeech = ComposerSpeech()
    ) {
        _text = text
        _attachments = attachments
        self.placeholder = placeholder
        self.isEnabled = isEnabled
        self.focusRequest = focusRequest
        self.takeFocus = takeFocus
        self.onFocusChange = onFocusChange
        self.onSubmit = onSubmit
        self.onNotice = onNotice
        self.onDropTargetChange = onDropTargetChange
        self.showsDropHighlight = showsDropHighlight
        self.expanded = expanded
        self.minimumHeight = minimumHeight
        self.trailingInset = trailingInset
        self.speech = speech
        self.beforeReplacingDraft = beforeReplacingDraft
    }

    private var isDropTargeted: Bool {
        isTextDropTargeted || isChipDropTargeted
    }

    private var listeningHint: String {
        speech.control.isHold
            ? "Listening… Release \(VaporShortcut.optionKey) to insert, or hold \(VaporShortcut.optionKey) and press Return to send."
            : "Listening… Press \(VaporShortcut.dictate.symbols) or Escape to pause."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            VaporComposerTextArea(
                text: $text,
                placeholder: placeholder,
                isEnabled: isEnabled,
                focusRequest: focusRequest,
                takeFocus: takeFocus,
                onFocusChange: onFocusChange,
                onSubmit: onSubmit,
                onAttach: { VaporComposer.append($0, to: $attachments) },
                onNotice: onNotice,
                onWidthChange: { width in
                    if textWidth != width { textWidth = width }
                },
                onDropTargetChange: { isTextDropTargeted = $0 },
                beforeReplacingDraft: beforeReplacingDraft,
                speech: speech,
                trailingInset: trailingInset
            )
            .padding(.trailing, -trailingInset)
            .frame(height: expanded ? nil : max(minimumHeight, VaporComposerMetrics.height(for: text, width: textWidth)))
            .frame(minHeight: minimumHeight, maxHeight: expanded ? .infinity : nil)
            // The box follows the text in one step; an ambient animation would lag the caret.
            .transaction { $0.animation = nil }

            if speech.control.phase == .listening {
                HStack(spacing: 6) {
                    VaporVoiceWaveform(levels: speech.levels)
                    Text(verbatim: speech.caption.isEmpty ? listeningHint : String(speech.caption.suffix(expanded ? 750 : 180)))
                        .font(VaporFont.regular(expanded ? 14 : 12))
                        .foregroundStyle(speech.caption.isEmpty ? VaporTheme.inkMuted : VaporTheme.ink)
                        .lineLimit(expanded ? 5 : 3)
                        .truncationMode(.head)
                }
                .padding(.top, 2)
                // The caption is not read aloud: VoiceOver's own speech would reach the microphone.
                .accessibilityHidden(true)
                .accessibilityIdentifier("vapor.dispatch.dictationPreview")
            }

            VaporSessionSlot(.composerTextTransforms, onAction: { action in
                guard isEnabled, let transform = ComposerTextTransform(rawValue: action) else { return }
                let replacement = transform.apply(to: text)
                if replacement != text { beforeReplacingDraft(); text = replacement }
            })
            VaporSessionSlot(.composerTools, task: nil)
            if isEnabled || !attachments.isEmpty {
                footer
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // A short panel must shrink the list below, never the prompt: squeezed, the
        // attachment chips draw over the field's border and the controls under it.
        .fixedSize(horizontal: false, vertical: !expanded)
        .overlay {
            if showsDropHighlight, isDropTargeted {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(VaporTheme.accent.opacity(0.07))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(VaporTheme.accent.opacity(0.60), lineWidth: 1)
                    )
                    .padding(.horizontal, -5)
                    .padding(.vertical, -4)
                    .allowsHitTesting(false)
            }
        }
        // Inside the text view AppKit delivers the drag to the text view itself; this covers the chip row.
        .onDrop(of: [UTType.fileURL], isTargeted: $isChipDropTargeted) { providers in
            guard isEnabled else { return false }
            let target = $attachments
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in
                        VaporComposer.append(ComposerAttachmentStore.importFileURLs([url]), to: target)
                    }
                }
            }
            return !providers.isEmpty
        }
        .onChange(of: isDropTargeted) { _, targeted in
            onDropTargetChange(targeted)
        }
    }

    /// The attachments, under the text. Empty until something is attached.
    private var footer: some View {
        VaporSessionSlot(.composerChips, task: nil) {
            if !attachments.isEmpty {
                ComposerChipRow(attachments: attachments, isEnabled: isEnabled) { removed in
                    attachments.removeAll { $0.id == removed.id }
                }
                .opacity(isEnabled ? 1 : 0.45)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Attachments")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Appends attachments whose path is not attached yet.
    @MainActor
    private static func append(_ new: [ComposerAttachment], to target: Binding<[ComposerAttachment]>) {
        var current = target.wrappedValue
        let before = current.count
        for attachment in new where !current.contains(where: { $0.path == attachment.path }) {
            current.append(attachment)
        }
        if current.count != before {
            target.wrappedValue = current
        }
    }
}
