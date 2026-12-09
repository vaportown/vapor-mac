import XCTest
@testable import VaporMacCore

final class InputMethodGuardTests: XCTestCase {
    // spec: compose.ime.guard (not yet in the pinned spec)
    func testNothingTheComposerDoesOnAKeyRunsWhileAnInputMethodIsComposing() {
        for action in ComposerAction.allCases {
            XCTAssertEqual(InputMethodGuard.decide(action, hasMarkedText: false), .run, action.rawValue)
            XCTAssertNotEqual(InputMethodGuard.decide(action, hasMarkedText: true), .run, action.rawValue)
        }
        for action in [ComposerAction.send, .continueList, .indentList, .outdentList, .chooseMenuItem, .wrapSelection] {
            XCTAssertEqual(InputMethodGuard.decide(action, hasMarkedText: true), .leaveToInputMethod, action.rawValue)
        }
        XCTAssertEqual(InputMethodGuard.decide(.restyle, hasMarkedText: true), .afterComposition)
    }
}
