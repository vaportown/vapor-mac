// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit

extension SnapshotRenderer {
    /// Text links and scroller parts can be present alongside NSAccessibilityElement.
    /// Ask AppKit for the Objective-C collection before inspecting individual children.
    static func accessibilityChildren(of node: AnyObject) -> [NSObject] {
        guard let item = node as? NSObject else { return [] }
        var result = [NSObject]()
        var seen = Set<ObjectIdentifier>()
        for key in [#selector(NSView.accessibilityChildrenInNavigationOrder), #selector(NSView.accessibilityChildren)] {
            guard item.responds(to: key), let children = item.perform(key)?.takeUnretainedValue() as? NSArray else { continue }
            for case let child as NSObject in children where seen.insert(ObjectIdentifier(child)).inserted {
                result.append(child)
            }
        }
        return result
    }
}

#if DEBUG
import os
import SwiftUI
import VaporMacCore
import VaporUI

extension SnapshotRenderer {
    static func renderCompact(to folder: URL, baseNow: UInt64) throws -> [String] {
        let review = folder.appendingPathComponent("compact-answer-review.png")
        try renderAnswerReview(to: review)
        return try [review.path] + renderPromptHistory(in: folder, baseNow: baseNow)
    }

    // spec[verify notification.inbox.always] spec[verify ui.action.primary]
    private static func renderAnswerReview(to url: URL) throws {
        let request = try JSONDecoder().decode(NotificationFormRecord.self, from: Data(#"""
        {"id":"ntf_preview","title":"Publish the preview build?","body":"The signed build is ready for the test team.",
         "state":"open","updated":"2026-12-11T09:00:00.000Z","mission_id":"preview-build",
         "request":{"answer_path":"mailbox","actions":[{"id":"approve","label":"Approve"},{"id":"decline","label":"Decline"}]}}
        """#.utf8))
        let page = try JSONDecoder().decode(NotificationFormList.self, from: Data(#"""
        {"needs_you":1,"items":[{"id":"ntf_preview","title":"Publish the preview build?",
         "mission_id":"preview-build","updated":"2026-12-11T09:00:00.000Z"}]}
        """#.utf8))
        let attempted = OSAllocatedUnfairLock(initialState: false)
        let access = NotificationFormAccess(host: "studio", mountID: "review", surface: "mac",
            receiptKey: { _ in String(repeating: "a", count: 32) },
            list: { _ in page }, show: { id in
                guard id == request.id else { throw CocoaError(.fileNoSuchFile) }
                return request
            }, answer: { _, _ in
                attempted.withLock { $0 = true }
                throw CocoaError(.userCancelled)
            })
        let view = NeedsYouForms(access: access)
            .environment(\.accessibilityEnabled, true).environment(\.scenePhase, .active)
        try renderPNG(view: view, to: url, size: CGSize(width: 320, height: 440)) { host in
            for id in ["notification-row-" + request.id, "notification-form-approve"] {
                let button = try element(in: host, id: id)
                guard button.accessibilityPerformPress?() == true else { throw failure(id) }
            }
            _ = try element(in: host, text: request.title, inScroll: true)
            _ = try element(in: host, text: "Review answer", inScroll: true)
            _ = try element(in: host, text: "Approve", inScroll: true)
            _ = try element(in: host, id: "notification-form-recipient", text: "Answer to Mission preview-build", inScroll: true)
            _ = try element(in: host, id: "notification-form-confirm", text: "Send answer", inScroll: true)
            _ = try element(in: host, text: "Cancel", inScroll: true)
        }
        guard !attempted.withLock({ $0 }) else { throw failure("Review sent an answer") }
    }

    // spec[verify compose.editor.round-trip] spec[verify writing.send.draft-only]
    private static func renderPromptHistory(in folder: URL, baseNow: UInt64) throws -> [String] {
        let sessions = folder.appendingPathComponent("compact-prompt-sessions.png")
        let expanded = folder.appendingPathComponent("compact-prompt-expanded.png")
        let history = folder.appendingPathComponent("compact-prompt-history.png")
        let size = MainWindowMetrics.minimumSize
        let store = makeStore(nowSecs: baseNow, tasks: gridTasks(count: 12, nowSecs: baseNow))
        let earlier = "Check the release notes."
        store.dispatchPrompt = earlier
        store.dispatchPrompt = ""
        var model: MainWindowModel?
        let view = makeMainWindow(store: store) { state, _ in model = state }
            .environment(\.accessibilityEnabled, true)
        guard let model, let first = model.layout(store).sessions.first else { throw failure("Missing sessions") }

        try renderPNG(view: view, to: history, size: size) { host in
            @MainActor func editors(in view: NSView) -> [VaporComposerTextView] {
                if let editor = view as? VaporComposerTextView { return [editor] }
                return view.subviews.flatMap { editors(in: $0) }
            }
            guard let editor = editors(in: host).first, let scroll = editor.enclosingScrollView else {
                throw failure("Missing prompt editor")
            }
            let draft = "Check the build logs.\nExplain the first failure."
            editor.insertText(draft, replacementRange: NSRange(location: 0, length: 0))
            let selection = (draft as NSString).range(of: "first failure")
            editor.setSelectedRange(selection)

            @MainActor func checkDraft() throws {
                _ = try element(in: host, id: "vapor.dispatch.send")
                let active = editors(in: host)
                guard active.count == 1, active.first === editor, editor.string == draft, store.dispatchPrompt == draft,
                      editor.selectedRange() == selection, store.lastDispatch == nil, store.visiblePendingDispatches.isEmpty
                else { throw failure("Reading changed the draft, selection, or dispatch state") }
            }
            _ = try element(in: host, id: "vapor.grid.cell." + first.hostIdentity, inScroll: true)
            try checkDraft()
            guard model.promptLayout == .grid, visibleTextField(in: host, placeholder: "Filter") != nil else {
                throw failure("Missing session filter above the grid")
            }
            let height = scroll.bounds.height
            try writePNG(host, to: sessions, size: size)

            let expand = try element(in: host, id: "vapor.prompt.expand", text: "Expand prompt")
            guard expand.accessibilityPerformPress?() == true else { throw failure("Expand prompt") }
            _ = try element(in: host, id: "vapor.prompt.expand", text: "Collapse prompt")
            guard model.pane == .newSession, model.promptLayout == .expanded, scroll.bounds.height > height + 64 else {
                throw failure("Expanding did not give the editor more space")
            }
            try checkDraft()
            try writePNG(host, to: expanded, size: size)

            for id in ["vapor.prompt.history", "vapor.composer.history.draft"] {
                let button = try element(in: host, id: id, inScroll: id.hasSuffix(".draft"))
                guard button.accessibilityPerformPress?() == true else { throw failure(id) }
            }
            _ = try element(in: host, id: "vapor.composer.history.useDraft", text: "Use draft", inScroll: true)
            // Local search finishes asynchronously. Wait for results before capturing the preview.
            _ = try element(in: host, text: "From sessions available on this device", inScroll: true)
            _ = try element(in: host, id: "vapor.composer.history.draft", inScroll: true, enabled: true)
            // The selectable document and its links are siblings of the control.
            _ = try element(in: host, text: earlier, inScroll: true)
            guard visibleTextField(in: host, placeholder: "Search prompts") != nil else {
                throw failure("Missing visible prompt search field")
            }
            guard model.promptLayout == .reading(returnToExpanded: true), model.pane == .newSession else {
                throw failure("Recent prompts replaced the editor")
            }
            try checkDraft()
        }
        return [sessions.path, expanded.path, history.path]
    }

    /// Route real AppKit events through the window monitor without posting
    /// to the system, ordering a window, or contacting a host.
    static func renderKeyboard(in folder: URL, baseNow: UInt64) throws -> [String] {
        let editing = folder.appendingPathComponent("keyboard-edit.png")
        let browsing = folder.appendingPathComponent("keyboard-grid.png")
        let back = folder.appendingPathComponent("keyboard-resume.png")
        let size = CGSize(width: 1120, height: 780)
        let store = makeStore(nowSecs: baseNow, tasks: gridTasks(count: 12, nowSecs: baseNow))
        let controller = MainWindowController(store: store, managesActivationPolicy: false,
                                              canCheckForUpdates: { false }, onCheckForUpdates: {}, onQuit: {})
        let model = controller.model
        let draft = "Check the last build.\nKeep the release notes here."
        store.dispatchPrompt = draft
        let view = MainWindowView(store: store, model: model, overlayCoordinator: controller.overlayCoordinator,
                                  canCheckForUpdates: false, onCheckForUpdates: {}, onQuit: {})
            .environment(\.accessibilityEnabled, true)
            .transaction { $0.disablesAnimations = true }
        try renderPNG(view: view, to: back, size: size) { host in
            @MainActor func prompt(in view: NSView) -> VaporComposerTextView? {
                if let editor = view as? VaporComposerTextView { return editor }
                for child in view.subviews {
                    if let editor = prompt(in: child) { return editor }
                }
                return nil
            }
            guard let editor = prompt(in: host), let window = host.window, !window.isVisible else {
                throw failure("Missing offscreen composer")
            }
            controller.bindGrid(in: window)
            @MainActor func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = [],
                                editing: Bool = false) throws {
                guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: text,
                    charactersIgnoringModifiers: text, isARepeat: false, keyCode: code),
                    (controller.handleKeyDown(event, in: window) != nil) == editing else {
                    throw failure("Unexpected handler for key " + String(code))
                }
            }
            // AppKit moves first responder synchronously. The composer updates
            // its SwiftUI focus indicator on a later main actor turn.
            @MainActor func edit() throws {
                try key(45, "n", .command)
                _ = try element(in: host, id: "vapor.prompt.browse")
            }
            @MainActor func waitForPanel(_ selection: String?) throws {
                // Return opens the panel synchronously. Focus loss and the
                // resulting accessibility tree can arrive on different turns.
                guard let selection, model.panelSelection == selection, window.firstResponder !== editor else {
                    throw failure("Expected the selected panel with focus outside the editor")
                }
                _ = try element(in: host, id: "vapor.panel", excluding: "vapor.prompt.browse", timeout: .seconds(5))
            }
            try edit()
            guard window.firstResponder === editor else { throw failure("New session did not focus the editor") }
            let draftRange = (draft as NSString).range(of: "last build")
            editor.setSelectedRange(draftRange)
            try key(MainWindowKeys.downArrow, "\u{f701}", editing: true)
            guard model.selection == nil else { throw failure("The grid moved while editing") }
            try writePNG(host, to: editing, size: size)

            try key(MainWindowKeys.escapeKey, "\u{1b}")
            let rows = model.navigationRows(store)
            guard window.firstResponder !== editor, rows.count > 1, rows[0].count > 1 else {
                throw failure("Expected a wide grid after leaving the prompt")
            }
            try key(MainWindowKeys.downArrow, "\u{f701}")
            try key(MainWindowKeys.rightArrow, "\u{f703}")
            guard model.selection == rows[0][1] else { throw failure("Right skipped the adjacent session") }
            try key(MainWindowKeys.downArrow, "\u{f701}")
            guard model.selection == rows[1][min(1, rows[1].count - 1)] else { throw failure("Down skipped a row") }
            try key(MainWindowKeys.returnKey, "\r")
            let selected = model.selection
            try waitForPanel(selected)
            guard model.selection == selected, model.panelSelection == selected, window.firstResponder !== editor else {
                throw failure("Opening the panel stole grid focus")
            }
            try writePNG(host, to: browsing, size: size)

            try edit()
            guard window.firstResponder === editor, editor.string == draft, editor.selectedRange() == draftRange,
                  store.dispatchPrompt == draft, store.lastDispatch == nil, store.visiblePendingDispatches.isEmpty else {
                throw failure("Returning to the prompt changed the draft or sent it")
            }
            try key(MainWindowKeys.escapeKey, "\u{1b}")
            try waitForPanel(selected)
            guard model.selection == selected, model.panelSelection == selected, window.firstResponder !== editor else {
                throw failure("Escape closed the conversation before leaving the editor")
            }
            try edit()
            guard window.firstResponder === editor, editor.selectedRange() == draftRange, editor.string == draft,
                  model.panelSelection == selected, store.dispatchPrompt == draft, store.lastDispatch == nil,
                  store.visiblePendingDispatches.isEmpty else {
                throw failure("The resumed prompt lost focus, selection, session or draft")
            }
        }
        // The accessibility tree can expose the correct panel before it
        // paints. The replay disables animations, so both checkpoints must
        // already show text in the reader, away from its header and footer.
        for url in [browsing, back] {
            guard let image = NSBitmapImageRep(data: try Data(contentsOf: url)) else {
                throw failure("Cannot read " + url.lastPathComponent)
            }
            var darkest: CGFloat = 1
            var lightest: CGFloat = 0
            for y in stride(from: image.pixelsHigh / 8, to: image.pixelsHigh * 7 / 8, by: 8) {
                for x in stride(from: image.pixelsWide / 2 + 32, to: image.pixelsWide - 32, by: 8) {
                    if let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) {
                        darkest = min(darkest, color.brightnessComponent)
                        lightest = max(lightest, color.brightnessComponent)
                    }
                }
            }
            guard lightest - darkest > 0.35 else { throw failure("Blank reader in " + url.lastPathComponent) }
        }
        return [editing.path, browsing.path, back.path]
    }

    static func failure(_ message: String) -> NSError {
        NSError(domain: "VaporSnapshotRenderer", code: 4, userInfo: [NSLocalizedDescriptionKey: message])
    }

    static func element(in host: NSView, id: String? = nil, text: String? = nil, inScroll: Bool = false,
                        enabled: Bool = false, excluding: String? = nil, timeout: Duration = .seconds(2)) throws -> AnyObject {
        guard let window = host.window, !window.isVisible else { throw failure("Expected an offscreen window") }
        @MainActor func insideScroll(_ frame: NSRect, in view: NSView) -> Bool {
            if let surface = view as? VaporSceneView, let scene = surface.scene, !surface.isHiddenOrHasHiddenAncestor {
                let clip = window.convertToScreen(surface.convert(surface.visibleRect, to: nil))
                if clip.insetBy(dx: -1, dy: -1).contains(frame),
                   scene.nodes.contains(where: { node in
                       guard node.role != nil, !node.visibleRect.isEmpty else { return false }
                       let uncut = window.convertToScreen(surface.convert(node.rect, to: nil))
                       return node.clip.insetBy(dx: -1, dy: -1).contains(node.rect)
                           && uncut.insetBy(dx: -1, dy: -1).contains(frame)
                   }) { return true }
            }
            if let scroll = view as? NSScrollView {
                let clip = scroll.contentView
                let rect = window.convertToScreen(clip.convert(clip.visibleRect, to: nil))
                if rect.insetBy(dx: -1, dy: -1).contains(frame) { return true }
            }
            return view.subviews.contains { insideScroll(frame, in: $0) }
        }

        let deadline = ContinuousClock.now + timeout
        var yieldedToAppKit = false
        while true {
            host.layoutSubtreeIfNeeded()
            flushScenes(in: host)
            var seen = Set<ObjectIdentifier>()
            @MainActor func find(_ item: NSObject, id: String?, text: String?, enabled: Bool, inScroll: Bool) -> AnyObject? {
                guard seen.count < 512, seen.insert(ObjectIdentifier(item)).inserted else { return nil }
                let node = item as AnyObject
                @MainActor func value(_ key: Selector) -> String? {
                    item.responds(to: key) ? item.perform(key)?.takeUnretainedValue() as? String : nil
                }
                if id == nil || value(#selector(NSView.accessibilityIdentifier)) == id,
                   !enabled || node.isAccessibilityEnabled?() == true,
                   text == nil || value(#selector(NSView.accessibilityLabel)) == text || value(#selector(NSView.accessibilityValue)) == text,
                   let frame = node.accessibilityFrame?(), !frame.isEmpty,
                   id?.hasPrefix("vapor.prompt.") != true || (frame.width >= 28 && frame.height >= 28),
                   window.frame.insetBy(dx: -1, dy: -1).contains(frame),
                   !inScroll || insideScroll(frame, in: host) { return node }
                for child in accessibilityChildren(of: item) {
                    if let hit = find(child, id: id, text: text, enabled: enabled, inScroll: inScroll) { return hit }
                }
                return nil
            }
            if let hit = find(host, id: id, text: text, enabled: enabled, inScroll: inScroll) {
                guard let excluding else { return hit }
                seen.removeAll(keepingCapacity: true)
                // The outgoing control may be disabled or carry a different
                // label. Only its own identifier and visibility matter.
                if find(host, id: excluding, text: nil, enabled: false, inScroll: false) == nil { return hit }
            }
            // Cold layout and accessibility discovery can consume the whole
            // deadline with the first frame still disabled. Always give the
            // pending view update one turn, then inspect the delivered frame.
            guard !yieldedToAppKit || ContinuousClock.now < deadline else { break }
            yieldedToAppKit = true
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        throw failure("Expected visible control or text: " + (id ?? text ?? "") + (excluding.map { " without " + $0 } ?? ""))
    }
}
#endif
