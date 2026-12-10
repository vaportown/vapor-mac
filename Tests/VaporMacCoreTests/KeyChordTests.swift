// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

/// A shortcut is written Command, Control, Option, Shift, then the key, wherever it shows.
final class KeyChordTests: XCTestCase {
    private typealias Keys = MainWindowKeys

    func testModifiersAreWrittenCommandFirstWhateverOrderTheyAreGivenIn() {
        let chord = KeyChord([.shift, .option, .control, .command], "K")
        XCTAssertEqual(chord.symbols, "⌘⌃⌥⇧K")
        XCTAssertEqual(chord.spoken, "Command-Control-Option-Shift-K")
        XCTAssertEqual(chord.caps, [.command, .control, .option, .shift, .key("K")])
        XCTAssertEqual(chord.caps.map(\.symbol).joined(), chord.symbols)
    }

    func testAKeyIsSpokenByItsNameAndShownByItsCap() {
        XCTAssertEqual(VaporShortcut.dispatch.symbols, "⌘↩")
        XCTAssertEqual(VaporShortcut.dispatch.spoken, "Command-Return")
        XCTAssertEqual(VaporShortcut.escape.caps, [.key("Esc")])
        XCTAssertEqual(VaporShortcut.escape.spoken, "Escape")
        XCTAssertEqual(VaporShortcut.archive.spoken, "Command-Delete")
        XCTAssertEqual(VaporShortcut.moveEarlier.symbols, "⌘⌥←")
    }

    func testATooltipNamesTheActionThenTheShortcut() {
        XCTAssertEqual(VaporShortcut.rename.labelling("Rename"), "Rename (⌘R)")
        XCTAssertEqual(VaporShortcut.dictate.labelling("Dictate"), "Dictate (⌘⇧C)")
        XCTAssertEqual(VaporShortcut.optionClick, "⌥-click")
    }

    func testTheShortcutThatOpensThePanelIsTheRecordedDefault() {
        XCTAssertEqual(VaporShortcut.openPanel, ShortcutBinding.default.chord)
        XCTAssertEqual(VaporShortcut.openPanel.symbols, "⌘⇧V")
        XCTAssertEqual(VaporShortcut.openPanel.spoken, "Command-Shift-V")
        XCTAssertEqual(ShortcutBinding.default.displayString, VaporShortcut.openPanel.symbols)
        XCTAssertEqual(ShortcutBinding.default.spokenName, VaporShortcut.openPanel.spoken)
    }

    func testARecordedShortcutIsWrittenTheSameWay() {
        let recorded = ShortcutBinding(keyCode: 0x28, modifiers: [.option, .command], key: "K")
        XCTAssertEqual(recorded.chord.symbols, "⌘⌥K")
        XCTAssertEqual(recorded.chord.caps, [.command, .option, .key("K")])
    }

    /// The list says what the main window's key map does: a hint cannot name a key that
    /// does something else.
    func testTheListedShortcutsAreTheOnesTheMainWindowActsOn() {
        let selected = Keys.Context(pane: .sessions, hasSelection: true)
        func intent(_ chord: KeyChord, keyCode: UInt16 = 0, context: Keys.Context? = nil) -> Keys.Intent? {
            Keys.intent(
                keyCode: keyCode,
                characters: keyCode == 0 ? chord.key.lowercased() : "",
                command: chord.modifiers.contains(.command),
                shift: chord.modifiers.contains(.shift),
                option: chord.modifiers.contains(.option),
                control: chord.modifiers.contains(.control),
                context: context ?? selected
            )
        }
        XCTAssertEqual(intent(VaporShortcut.newSession), .newSession)
        XCTAssertEqual(intent(VaporShortcut.filter), .focusFilter)
        XCTAssertEqual(intent(VaporShortcut.settings), .showSettings)
        XCTAssertEqual(intent(VaporShortcut.forum), .showForum)
        XCTAssertEqual(intent(VaporShortcut.browser), .openBrowser)
        XCTAssertEqual(intent(VaporShortcut.openInRex), .openSelected)
        XCTAssertEqual(intent(VaporShortcut.rename), .renameSelected)
        XCTAssertEqual(intent(VaporShortcut.pin), .togglePin)
        XCTAssertEqual(intent(VaporShortcut.showArchived), .toggleArchive)
        XCTAssertEqual(
            intent(VaporShortcut.dispatch, keyCode: Keys.returnKey, context: Keys.Context(pane: .newSession)),
            .dispatch
        )
        XCTAssertEqual(intent(VaporShortcut.escape, keyCode: Keys.escapeKey), .escape)
        XCTAssertEqual(intent(VaporShortcut.moveEarlier, keyCode: Keys.leftArrow), .moveCell(.left))
        XCTAssertEqual(intent(VaporShortcut.moveLater, keyCode: Keys.rightArrow), .moveCell(.right))
    }
}
