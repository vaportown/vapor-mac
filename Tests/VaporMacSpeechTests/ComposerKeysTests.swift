// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore
@testable import VaporSpeechCore

final class ComposerKeysTests: XCTestCase {
    private func intent(
        _ characters: String,
        keyCode: UInt16 = 0x08,
        command: Bool = true,
        shift: Bool = true,
        option: Bool = false,
        control: Bool = false,
        focused: Bool = true,
        marked: Bool = false
    ) -> ComposerKeys.Intent? {
        ComposerKeys.intent(
            keyCode: keyCode, characters: characters, command: command, shift: shift,
            option: option, control: control, composerFocused: focused, hasMarkedText: marked
        )
    }

    func testShiftCommandCTogglesSpeechInAFocusedComposer() {
        XCTAssertEqual(intent("C"), .speechToggle)
        XCTAssertEqual(intent("c"), .speechToggle)
        XCTAssertEqual(intent("с", keyCode: 0x08), .speechToggle, "a Cyrillic layout falls back to the physical key")
    }

    func testOnlyWhileAComposerHasFocus() {
        XCTAssertNil(intent("C", focused: false), "never a global shortcut")
        XCTAssertNil(intent("C", marked: true), "an input method's keys are its own")
    }

    func testOtherChordsAreNotTheToggle() {
        XCTAssertNil(intent("c", shift: false), "Command-C copies")
        XCTAssertNil(intent("c", option: true), "Command-Option-Shift-C is left for meetings")
        XCTAssertNil(intent("c", control: true))
        XCTAssertNil(intent("v", keyCode: 0x09))
        XCTAssertNil(intent("C", command: false))
    }

    /// Checked against every key the app binds or reserves, so the toggle takes nothing away.
    func testTheToggleCollidesWithNoOtherShortcut() {
        let toggle = ComposerKeys.speechToggle
        XCTAssertEqual(toggle.id, "speech.toggle")
        // The label is made from the keys the composer listens for, so the two cannot differ.
        XCTAssertEqual(toggle.chord, VaporShortcut.dictate)
        XCTAssertEqual(toggle.chord.symbols, "⌘⇧C")
        XCTAssertEqual(SpeechControlWords.shortcutSpoken, "Command-Shift-C")
        XCTAssertTrue(SpeechControlWords.idleTooltip.hasPrefix("Dictate (⌘⇧C)."))

        // The panel's default global shortcut is Command-Shift-V.
        let binding = ShortcutBinding(keyCode: UInt32(toggle.keyCode), modifiers: [.command, .shift], key: "C")
        XCTAssertFalse(binding.sameKeys(as: .default))

        // The shortcut recorder asks before taking it as the global panel shortcut.
        let reserved = ReservedShortcut.match(binding)
        XCTAssertEqual(reserved?.owner, .vapor)
        if case .confirmReserved = ShortcutRecorder.interpret(keyCode: 0x08, modifiers: [.command, .shift], character: "c") {
        } else {
            XCTFail("the recorder must ask before taking the dictation key")
        }
        let warning = reserved?.warning(for: binding) ?? ""
        XCTAssertFalse(warning.contains("\u{2014}"))
        for word in ["simply", "just", "now", "still"] {
            XCTAssertFalse(warning.lowercased().split(separator: " ").contains(Substring(word)), warning)
        }

        // The main window's key map gives Command-Shift-C no meaning in any pane or focus.
        let panes: [MainWindowKeys.Pane] = [.sessions, .newSession, .pool, .forum, .settings]
        for pane in panes {
            for typing in [false, true] {
                let context = MainWindowKeys.Context(pane: pane, isTyping: typing, isComposerFocused: typing)
                for characters in ["c", "C"] {
                    XCTAssertNil(MainWindowKeys.intent(
                        keyCode: 0x08, characters: characters, command: true, shift: true,
                        option: false, control: false, context: context
                    ), "\(pane) typing=\(typing)")
                }
            }
        }
    }

    func testTypingKeysPauseAndOthersDoNot() {
        XCTAssertTrue(ComposerKeys.changesText(characters: "a", command: false, control: false))
        XCTAssertTrue(ComposerKeys.changesText(characters: "\r", command: false, control: false), "Return adds a line")
        XCTAssertTrue(ComposerKeys.changesText(characters: "\u{7F}", command: false, control: false), "Delete edits")
        XCTAssertFalse(ComposerKeys.changesText(characters: "\u{F700}", command: false, control: false), "an arrow")
        XCTAssertFalse(ComposerKeys.changesText(characters: "\u{1B}", command: false, control: false), "Escape")
        XCTAssertFalse(ComposerKeys.changesText(characters: "\t", command: false, control: false), "Tab")
        XCTAssertFalse(ComposerKeys.changesText(characters: "c", command: true, control: false))
        XCTAssertFalse(ComposerKeys.changesText(characters: "a", command: false, control: true))
        XCTAssertFalse(ComposerKeys.changesText(characters: "", command: false, control: false))
    }
}
