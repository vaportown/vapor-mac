// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import XCTest
import VaporMacCore
import VaporUI
@testable import VaporApp

final class ComposerAttachmentRowTests: XCTestCase {
    @MainActor
    func testRecoveredPromptKeepsTheComposerInkAfterClearingAndEditing() throws {
        let draft = CurrentPromptDraft()
        let binding = Binding(get: { draft.body.text }, set: { draft.edit(text: $0) })
        let area = VaporComposerTextArea(text: binding, placeholder: "", isEnabled: true, focusRequest: 0,
            onFocusChange: { _ in }, onSubmit: {}, onAttach: { _ in }, onNotice: { _ in },
            onWidthChange: { _ in }, onDropTargetChange: { _ in }, speech: ComposerSpeech(draft: draft))
        let scroll = VaporComposerScrollView(), editor = scroll.composerTextView
        let coordinator = area.makeCoordinator()
        coordinator.scrollView = scroll
        editor.delegate = coordinator
        coordinator.update(scroll)
        draft.edit(text: "Test")
        coordinator.update(scroll)
        draft.edit(text: "")
        coordinator.update(scroll)
        XCTAssertEqual(editor.typingAttributes[.font] as? NSFont, VaporComposerMetrics.font)
        XCTAssertNotNil(editor.typingAttributes[.foregroundColor])
        draft.recoverClearedDraft()
        coordinator.update(scroll)
        editor.insertText(" again", replacementRange: NSRange(location: 4, length: 0))
        XCTAssertEqual(editor.string, "Test again")
        let storage = try XCTUnwrap(editor.textStorage)
        let ink = NSColor(VaporTheme.ink).usingColorSpace(.sRGB)
        for offset in [0, 6] {
            XCTAssertEqual(storage.attribute(.font, at: offset, effectiveRange: nil) as? NSFont, VaporComposerMetrics.font)
            let color = try XCTUnwrap(storage.attribute(.foregroundColor, at: offset, effectiveRange: nil) as? NSColor)
            XCTAssertEqual(color.usingColorSpace(.sRGB), ink)
        }
    }

    /// Chips used to wrap to a second line the field had not made room for, over the controls
    /// below it. The chips are one row under the text however many there are, and the field
    /// is that one row taller than it is with none.
    @MainActor
    func testTheFieldGrowsByOneRowOfChipsHoweverManyImagesAreAdded() {
        let width: CGFloat = 310
        let host = NSHostingView(rootView: composer(images: 0, width: width))
        host.frame = CGRect(x: 0, y: 0, width: width, height: 400)
        host.layoutSubtreeIfNeeded()
        let empty = host.fittingSize
        host.rootView = composer(images: 1, width: width)
        host.layoutSubtreeIfNeeded()
        let one = host.fittingSize
        XCTAssertGreaterThan(one.height, empty.height + 16, "the field makes room for the chips")
        XCTAssertLessThan(one.height, empty.height + 34, "one row of chips, not two")
        for count in [2, 3, 6, 9, 14, 120] {
            host.rootView = composer(images: count, width: width)
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.fittingSize.height, one.height, accuracy: 0.5, "\(count) images")
        }
        host.rootView = composer(images: 0, width: width)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.fittingSize.height, empty.height, accuracy: 0.5, "the row goes when the last image does")
    }

    /// The border around the prompt used to give way in a short panel while its contents did not.
    @MainActor
    func testAShortPanelDoesNotSqueezeThePrompt() {
        let store = SnapshotRenderer.makeStore(nowSecs: 1_000, page: .pool, tasks: [], dispatchPrompt: "Match these")
        store.composerAttachments = [ComposerAttachment(kind: .image, path: "/tmp/a.png", displayName: "Pasted image")]
        let host = NSHostingController(rootView: DispatchBar(store: store, overlayCoordinator: VaporOverlayCoordinator()))
        let roomy = host.sizeThatFits(in: CGSize(width: 396, height: 1_000)).height
        let tight = host.sizeThatFits(in: CGSize(width: 396, height: 60)).height
        XCTAssertGreaterThan(roomy, 80)
        XCTAssertEqual(tight, roomy, accuracy: 0.5)
    }

    // spec[verify ui.button.effect] spec[verify ui.action.primary]
    @MainActor
    func testTheModelAndSendWrapInsteadOfClippingTheNarrowComposer() {
        let store = SnapshotRenderer.makeStore(nowSecs: 1_000, page: .pool, tasks: [], dispatchPrompt: "Test")
        store.selectedProvider = .antigravity
        let composer = DispatchBar(store: store, overlayCoordinator: VaporOverlayCoordinator())
        let host = NSHostingController(rootView: composer.dynamicTypeSize(.accessibility3))
        let wide = host.sizeThatFits(in: CGSize(width: 540, height: 1_000))
        let narrow = host.sizeThatFits(in: CGSize(width: 232, height: 1_000))
        XCTAssertLessThanOrEqual(narrow.width, 232.5)
        XCTAssertGreaterThanOrEqual(narrow.height - wide.height, DispatchBar.controlHeight - 1)
        let menu = host.sizeThatFits(in: CGSize(width: 410, height: 1_000))
        XCTAssertEqual(wide.height, menu.height, accuracy: 1)
    }

    @MainActor
    private func composer(images: Int, width: CGFloat) -> some View {
        VaporComposer(
            text: .constant("Match these"),
            attachments: .constant((0..<images).map {
                ComposerAttachment(id: "\($0)", kind: .image, path: "/tmp/\($0).png", displayName: "Pasted image")
            }),
            placeholder: "",
            isEnabled: true,
            focusRequest: 0,
            onFocusChange: { _ in },
            onSubmit: {},
            onNotice: { _ in }
        )
        .frame(width: width)
    }
}
