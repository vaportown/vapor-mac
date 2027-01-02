// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import VaporMacCore
@testable import VaporUI
import XCTest

final class VaporActionLabelTests: XCTestCase {
    // spec[verify ui.button.effect] spec[verify ui.button.icon]
    func testEveryPlacementHasAnAccessibleNameAndAllRequestedGlyphs() {
        for action in VaporAction.allCases {
            for placement in VaporActionPlacement.allCases {
                let style = action.style
                let label = VaporActionLabel(action, at: placement, glyphAvailable: true)
                let form = style.presentation(at: placement)
                XCTAssertEqual(label.name, style.label)
                XCTAssertEqual(label.hint, style.hint)
                XCTAssertEqual(label.text, form == .icon ? nil : style.label)
                XCTAssertEqual(label.glyph != nil, form != .label, "\(action) at \(placement)")
                if form == .icon { XCTAssertEqual(style.effect, .utility) }
                if form == .chevronLabel { XCTAssertEqual(label.glyph, .chevronLeft) }
            }
        }
    }

    // spec[verify ui.button.effect] spec[verify compose.send.observed-revision]
    func testTheComposerNamesTheNextStepAndKeepsTheShortcut() {
        for uncertain in [true, false] {
            for shares in [true, false] {
                let label = VaporActionLabel.promptAction(unconfirmed: uncertain, sharing: shares, disabledReason: nil)
                XCTAssertEqual(label.action, uncertain || shares ? .review : .send)
                XCTAssertEqual(label.text, uncertain || shares ? "Review" : "Send")
                XCTAssertEqual(label.name, uncertain ? "Review unconfirmed launch" : shares ? "Review shared content" : "Send prompt")
                XCTAssertTrue(label.hint.contains(VaporShortcut.dispatch.spoken))
                XCTAssertTrue(label.isEnabled)
                let blocked = VaporActionLabel.promptAction(unconfirmed: uncertain, sharing: shares, disabledReason: "Finish typing.")
                XCTAssertFalse(blocked.isEnabled)
                XCTAssertEqual(blocked.name, label.name)
                XCTAssertEqual(blocked.hint, "Finish typing.")
            }
        }
    }

    func testMissingIconKeepsTheVisibleAction() {
        let fallback = VaporActionLabel(.attach, at: .compactToolbar, glyphAvailable: false)
        XCTAssertNil(fallback.glyph)
        XCTAssertEqual(fallback.text, fallback.name)
        XCTAssertFalse(fallback.name.isEmpty)
        let send = VaporActionLabel(.send, at: .compactToolbar, target: "prompt", shortcut: VaporShortcut.dispatch)
        XCTAssertEqual(send.text, VaporAction.send.style.label)
        XCTAssertEqual(send.name, "Send prompt")
        XCTAssertTrue(send.hint.contains(VaporShortcut.dispatch.spoken))
        XCTAssertEqual(send.tooltip, VaporShortcut.dispatch.labelling(send.name))
        let disabled = VaporActionLabel(.send, target: "prompt", shortcut: VaporShortcut.dispatch,
                                        disabledReason: "Choose a Mac.")
        XCTAssertFalse(disabled.isEnabled)
        XCTAssertEqual(disabled.hint, "Choose a Mac.")
        XCTAssertEqual(disabled.tooltip, disabled.hint)
        XCTAssertEqual(disabled.name, send.name)
    }

    // spec[verify ui.action.primary]
    func testEmphasisRequiresAnEnabledCandidateAndDoesNotChangePermissionOrLoss() {
        XCTAssertNil(VaporAction.primary([]))
        let actions: [VaporAction] = [.stop, .remove, .allowOnce, .deny, .subscribe, .send, .editDraft]
        let primary = VaporAction.primary(actions.map { ($0, $0 != .send) })
        XCTAssertEqual(primary, .editDraft)
        XCTAssertEqual(actions.filter { VaporActionLabel($0).variant(primary: primary) == .inverted }, [.editDraft])
        let send = VaporActionLabel(.send, disabledReason: "Connect to a Mac.")
        XCTAssertEqual(send.variant(primary: .send), .secondary)
        XCTAssertEqual(VaporActionLabel(.stop).variant(primary: .stop), .destructive)
        XCTAssertEqual(VaporActionLabel(.allowOnce).variant(primary: .allowOnce), .secondary)
        XCTAssertEqual(VaporActionLabel(.subscribe).variant(primary: .subscribe), .secondary)
    }
}
