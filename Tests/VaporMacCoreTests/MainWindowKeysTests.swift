// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class MainWindowKeysTests: XCTestCase {
    private typealias Keys = MainWindowKeys

    private func intent(
        _ characters: String = "",
        keyCode: UInt16 = 0,
        command: Bool = false,
        shift: Bool = false,
        option: Bool = false,
        context: Keys.Context
    ) -> Keys.Intent? {
        Keys.intent(
            keyCode: keyCode,
            characters: characters,
            command: command,
            shift: shift,
            option: option,
            control: false,
            context: context
        )
    }

    private let list = Keys.Context(pane: .sessions)
    private let filtering = Keys.Context(pane: .sessions, isTyping: true, isFilterFocused: true)
    private let renaming = Keys.Context(pane: .sessions, isTyping: true, isRenaming: true)

    func testArrowsAndLettersBrowseTheList() {
        XCTAssertEqual(intent(keyCode: Keys.downArrow, context: list), .moveSelection(1))
        XCTAssertEqual(intent(keyCode: Keys.upArrow, context: list), .moveSelection(-1))
        XCTAssertEqual(intent("j", context: list), .moveSelection(1))
        XCTAssertEqual(intent("k", context: list), .moveSelection(-1))
        XCTAssertEqual(intent("/", context: list), .focusFilter)
        XCTAssertEqual(intent(keyCode: Keys.returnKey, context: list), .focusPanel, "Return stays in Vapor")
        XCTAssertEqual(intent(keyCode: Keys.enterKey, context: list), .focusPanel)
    }

    func testReturnWithNothingSelectedIsLeftAlone() {
        XCTAssertNil(intent(keyCode: Keys.returnKey, context: Keys.Context(pane: .sessions, hasSelection: false)))
    }

    func testWorkspaceChordsAndSelectedRowMenuMatchTheTerminal() {
        for command in [true, false] {
            XCTAssertEqual(intent("2", command: command, context: list), .showPool)
            XCTAssertEqual(intent("3", command: command, context: list), .showForum)
            XCTAssertEqual(intent("4", command: command, context: list), .showExtensions)
        }
        XCTAssertEqual(intent(".", context: list), .openSessionMenu)
        XCTAssertNil(intent(".", context: filtering))
        XCTAssertNil(intent(".", context: Keys.Context(pane: .sessions, hasSelection: false)))
    }

    func testTheFilterKeepsItsLettersButGivesTheListArrowsAndReturn() {
        XCTAssertNil(intent("j", context: filtering))
        XCTAssertNil(intent("k", context: filtering))
        XCTAssertNil(intent("/", context: filtering))
        XCTAssertEqual(intent(keyCode: Keys.downArrow, context: filtering), .moveSelection(1))
        XCTAssertEqual(intent(keyCode: Keys.returnKey, context: filtering), .focusPanel)
    }

    func testRenamingKeepsEveryTypingKeyIncludingReturnAndArrows() {
        XCTAssertNil(intent("j", context: renaming))
        XCTAssertNil(intent(keyCode: Keys.returnKey, context: renaming))
        XCTAssertNil(intent(keyCode: Keys.downArrow, context: renaming))
        XCTAssertNil(intent("r", command: true, context: renaming))
        XCTAssertNil(intent(keyCode: Keys.deleteKey, command: true, context: renaming))
        XCTAssertEqual(intent(keyCode: Keys.escapeKey, context: renaming), .escape)
    }

    func testCommandKeysWorkFromAnywhere() {
        for context in [list, filtering, renaming, Keys.Context(pane: .settings), Keys.Context(pane: .newSession, isTyping: true, isComposerFocused: true)] {
            XCTAssertEqual(intent("n", command: true, context: context), .newSession)
            XCTAssertEqual(intent("k", command: true, context: context), .focusFilter)
            XCTAssertEqual(intent("f", command: true, context: context), .focusFilter)
            XCTAssertEqual(intent(",", command: true, context: context), .showSettings)
            XCTAssertEqual(intent("1", command: true, context: context), .showSessions)
            XCTAssertEqual(intent("B", command: true, shift: true, context: context), .openBrowser)
        }
    }

    func testRenameAndArchiveNeedASelectedSessionInTheList() {
        XCTAssertEqual(intent("r", command: true, context: list), .renameSelected)
        XCTAssertEqual(intent(keyCode: Keys.deleteKey, command: true, context: list), .archiveSelected)
        XCTAssertNil(intent("r", command: true, context: Keys.Context(pane: .sessions, hasSelection: false)))
        XCTAssertNil(intent("r", command: true, context: Keys.Context(pane: .settings)))
        // Command-Delete in the filter deletes text, not a session.
        XCTAssertNil(intent(keyCode: Keys.deleteKey, command: true, context: filtering))
    }

    func testCommandReturnDispatchesOnlyWhenThePromptDoesNotHoldTheKeyboard() {
        XCTAssertEqual(intent(keyCode: Keys.returnKey, command: true, context: Keys.Context(pane: .newSession)), .dispatch)
        XCTAssertNil(intent(
            keyCode: Keys.returnKey,
            command: true,
            context: Keys.Context(pane: .newSession, isTyping: true, isComposerFocused: true)
        ))
        XCTAssertNil(intent(keyCode: Keys.returnKey, command: true, context: list))
    }

    func testListKeysDoNothingOutsideTheSessionsPane() {
        XCTAssertNil(intent("j", context: Keys.Context(pane: .settings)))
        XCTAssertNil(intent(keyCode: Keys.returnKey, context: Keys.Context(pane: .newSession)))
        XCTAssertNil(intent(keyCode: Keys.downArrow, context: Keys.Context(pane: .settings)))
    }

    func testGridKeysMoveTheSelectionAndTheCell() {
        XCTAssertEqual(intent(keyCode: Keys.leftArrow, context: list), .moveSelectionAcross(-1))
        XCTAssertEqual(intent(keyCode: Keys.rightArrow, context: list), .moveSelectionAcross(1))
        // In the filter, left and right move the text cursor.
        XCTAssertNil(intent(keyCode: Keys.leftArrow, context: filtering))
        for (code, direction) in [(Keys.leftArrow, Keys.Direction.left), (Keys.rightArrow, .right),
                                  (Keys.upArrow, .up), (Keys.downArrow, .down)] {
            XCTAssertEqual(intent(keyCode: code, command: true, option: true, context: list), .moveCell(direction))
            XCTAssertNil(intent(keyCode: code, command: true, option: true, context: renaming))
        }
        XCTAssertNil(intent(keyCode: Keys.upArrow, command: true, option: true,
                            context: Keys.Context(pane: .sessions, hasSelection: false)))
    }

    func testPinArchiveViewRexAndDensityKeys() {
        XCTAssertEqual(intent("p", command: true, context: list), .togglePin)
        XCTAssertNil(intent("p", command: true, context: filtering))
        XCTAssertEqual(intent("R", command: true, shift: true, context: list), .openSelected, "Rex is Command-Shift-R")
        XCTAssertNil(intent("=", command: true, context: filtering), "cell size keys wait while typing")
        XCTAssertNil(intent("-", command: true, context: renaming))
        XCTAssertNil(intent("R", command: true, shift: true, context: Keys.Context(pane: .sessions, hasSelection: false)))
        XCTAssertEqual(intent("A", command: true, shift: true, context: list), .toggleArchive)
        XCTAssertEqual(intent("A", command: true, shift: true, context: Keys.Context(pane: .settings)), .toggleArchive)
        XCTAssertEqual(intent("=", command: true, context: list), .changeDensity(1))
        XCTAssertEqual(intent("+", command: true, shift: true, context: list), .changeDensity(1))
        XCTAssertEqual(intent("-", command: true, context: list), .changeDensity(-1))
        XCTAssertNil(intent("-", command: true, context: renaming))
    }
}
