// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporMacCore

final class InputMethodGuardTests: XCTestCase {
    // spec: compose.ime.guard (not yet in the pinned spec)
    func testNothingTheComposerDoesOnAKeyRunsWhileAnInputMethodIsComposing() {
        for action in ComposerAction.allCases {
            XCTAssertEqual(InputMethodGuard.decide(action, hasMarkedText: false), .run, action.rawValue)
            XCTAssertNotEqual(InputMethodGuard.decide(action, hasMarkedText: true), .run, action.rawValue)
        }
        // Keys are the input method's while it composes.
        for action in [ComposerAction.send, .continueList, .indentList, .outdentList, .chooseMenuItem, .wrapSelection,
                       .deleteMarker] {
            XCTAssertEqual(InputMethodGuard.decide(action, hasMarkedText: true), .leaveToInputMethod, action.rawValue)
        }
        // Every other change to the text, its styling, or its saved copy waits for the composition.
        for action in [ComposerAction.insertChip, .restyle, .countWords, .applyFollowUp, .saveBody, .insertDictation,
                       .applyRemoteChange, .transformText] {
            XCTAssertEqual(InputMethodGuard.decide(action, hasMarkedText: true), .afterComposition, action.rawValue)
        }
    }
}
