// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

/// The global shortcut that opens the panel: its suggestion, storage, display, what the
/// recorder accepts, and what a refused registration leaves behind.
final class PanelShortcutTests: XCTestCase {
    private let optionCommandK = ShortcutBinding(keyCode: 0x28, modifiers: [.option, .command], key: "K")

    // MARK: Default and display

    // spec[verify onboarding.shortcut.default+2] spec[verify onboarding.shortcut.launcher]
    func testTheSuggestionIsOptionSpaceAndTheDefaultIsOff() {
        let binding = ShortcutBinding.suggested
        XCTAssertEqual(binding.keyCode, ShortcutKeys.space)
        XCTAssertEqual(binding.modifiers, [.option])
        XCTAssertEqual(binding.displayString, "⌥Space")
        XCTAssertEqual(binding.spokenName, "Option-Space")
        XCTAssertEqual(PanelShortcutSetting.suggested, .binding(binding))
        XCTAssertEqual(PanelShortcutSetting.default, .off)
    }

    func testModifiersReadCommandFirst() {
        let binding = ShortcutBinding(keyCode: 0x0B, modifiers: [.command, .shift, .option, .control], key: "B")
        XCTAssertEqual(binding.displayString, "⌘⌃⌥⇧B")
        XCTAssertEqual(binding.chord.caps, [.command, .control, .option, .shift, .key("B")])
        XCTAssertEqual(binding.spokenName, "Command-Control-Option-Shift-B")
    }

    func testModifierMasksAreCarbons() {
        // cmdKey, shiftKey, optionKey, and controlKey from Carbon's Events.h.
        XCTAssertEqual(ShortcutModifiers.command.rawValue, 0x0100)
        XCTAssertEqual(ShortcutModifiers.shift.rawValue, 0x0200)
        XCTAssertEqual(ShortcutModifiers.option.rawValue, 0x0800)
        XCTAssertEqual(ShortcutModifiers.control.rawValue, 0x1000)
    }

    func testKeysWithoutACharacterUseTheirOwnLabel() {
        XCTAssertEqual(ShortcutBinding(keyCode: 0x31, modifiers: [.control, .option]).displayString, "⌃⌥Space")
        XCTAssertEqual(ShortcutBinding(keyCode: 0x7A, modifiers: [.command]).displayString, "⌘F1")
        XCTAssertEqual(ShortcutBinding(keyCode: 0x7E, modifiers: [.command]).spokenName, "Command-Up Arrow")
        XCTAssertEqual(ShortcutBinding(keyCode: 0x5F, modifiers: [.command]).key, "Key 95")
    }

    // MARK: Storage

    func testABindingRoundTripsThroughItsStoredForm() throws {
        let setting = PanelShortcutSetting.binding(optionCommandK)
        let data = setting.encoded()
        XCTAssertEqual(PanelShortcutSetting.decode(data), setting)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["keyCode"] as? Int, 0x28)
        XCTAssertEqual(json["modifiers"] as? Int, 0x0900)
        XCTAssertEqual(json["display"] as? String, "⌘⌥K")
    }

    func testOffIsStoredExplicitly() {
        let data = PanelShortcutSetting.off.encoded()
        XCTAssertEqual(String(data: data, encoding: .utf8), #"{"off":true}"#)
        XCTAssertEqual(PanelShortcutSetting.decode(data), .off)
    }

    func testNothingOrSomethingUnusableStoredMeansTheDefault() {
        XCTAssertNil(PanelShortcutSetting.decode(nil))
        XCTAssertNil(PanelShortcutSetting.decode(Data("not json".utf8)))
        XCTAssertNil(PanelShortcutSetting.decode(Data(#"{"keyCode":9}"#.utf8)))
        // Shift alone, and a modifier key as the key, cannot open the panel safely.
        XCTAssertNil(PanelShortcutSetting.decode(Data(#"{"keyCode":9,"modifiers":512}"#.utf8)))
        XCTAssertNil(PanelShortcutSetting.decode(Data(#"{"keyCode":56,"modifiers":256}"#.utf8)))
    }

    func testTheDisplayStringIsRebuiltRatherThanTrusted() {
        let data = Data(#"{"keyCode":40,"modifiers":2304,"key":"K","display":"stale"}"#.utf8)
        XCTAssertEqual(PanelShortcutSetting.decode(data)?.binding?.displayString, "⌘⌥K")
    }

    func testAStoredLabelIsNotTrusted() {
        // A label that disagrees with the key code, or one far too long, is ignored.
        let wrong = Data(#"{"keyCode":9,"modifiers":768,"key":"Q"}"#.utf8)
        XCTAssertEqual(PanelShortcutSetting.decode(wrong)?.binding?.displayString, "⌘⇧V")
        let long = Data(("{\"keyCode\":9,\"modifiers\":768,\"key\":\"" + String(repeating: "W", count: 500) + "\"}").utf8)
        XCTAssertEqual(PanelShortcutSetting.decode(long)?.binding?.key, "V")
    }

    func testOutOfRangeStoredValuesAreRejected() {
        XCTAssertNil(PanelShortcutSetting.decode(Data(#"{"keyCode":4294967295,"modifiers":256}"#.utf8)))
        XCTAssertNil(PanelShortcutSetting.decode(Data(#"{"keyCode":128,"modifiers":256}"#.utf8)))
        // Bits outside Command, Shift, Option, and Control.
        XCTAssertNil(PanelShortcutSetting.decode(Data(#"{"keyCode":9,"modifiers":65792}"#.utf8)))
        XCTAssertNotNil(PanelShortcutSetting.decode(Data(#"{"keyCode":127,"modifiers":256}"#.utf8)))
    }

    func testLabelsAreShortAndKeepTheirTypedForm() {
        XCTAssertEqual(ShortcutBinding(keyCode: 0x1B, modifiers: [.option, .command], key: "ß").key, "ß")
        XCTAssertEqual(ShortcutBinding(keyCode: 0x09, modifiers: [.command, .shift], key: "м").key, "М")
        XCTAssertEqual(ShortcutBinding(keyCode: 0x09, modifiers: [.command, .shift], key: "longer").key, "V")
        XCTAssertEqual(ShortcutBinding(keyCode: 0x09, modifiers: [.command, .shift], key: "\u{7}").key, "V")
    }

    func testTheDefaultsKeyIsVersioned() {
        XCTAssertEqual(PanelShortcutSetting.defaultsKey, "vapor.shortcut.openPanel.v1")
    }

    // MARK: Recorder

    func testAShortcutNeedsCommandControlOrOption() {
        for modifiers: ShortcutModifiers in [[], [.shift]] {
            guard case .rejected(.needsModifier(let binding)) = ShortcutRecorder.interpret(
                keyCode: 0x28, modifiers: modifiers, character: "k"
            ) else { return XCTFail("accepted \(modifiers)") }
            XCTAssertTrue(ShortcutRecorder.Rejection.needsModifier(binding).message.contains(binding.displayString))
        }
        for modifiers: ShortcutModifiers in [[.command], [.control], [.option], [.control, .shift]] {
            XCTAssertEqual(
                ShortcutRecorder.interpret(keyCode: 0x28, modifiers: modifiers, character: "k"),
                .accept(ShortcutBinding(keyCode: 0x28, modifiers: modifiers, key: "K"))
            )
        }
    }

    func testAModifierPressedAloneKeepsTheRecorderListening() {
        XCTAssertEqual(ShortcutRecorder.interpret(keyCode: 0x37, modifiers: [.command], character: ""), .waiting)
        XCTAssertEqual(ShortcutRecorder.interpret(keyCode: 0x38, modifiers: [.shift, .command], character: ""), .waiting)
    }

    func testEscapeAloneCancelsAndEscapeWithAModifierIsAShortcut() {
        XCTAssertEqual(ShortcutRecorder.interpret(keyCode: 0x35, modifiers: [], character: "\u{1b}"), .cancel)
        XCTAssertEqual(
            ShortcutRecorder.interpret(keyCode: 0x35, modifiers: [.control], character: "\u{1b}"),
            .accept(ShortcutBinding(keyCode: 0x35, modifiers: [.control], key: "Esc"))
        )
    }

    func testTheLabelComesFromTheTypedCharacter() {
        // On a French AZERTY keyboard the key at the US "Q" position types "a".
        XCTAssertEqual(
            ShortcutRecorder.interpret(keyCode: 0x0C, modifiers: [.option, .command], character: "a"),
            .accept(ShortcutBinding(keyCode: 0x0C, modifiers: [.option, .command], key: "A"))
        )
        // Keys that type nothing visible keep their own label.
        XCTAssertEqual(
            ShortcutRecorder.interpret(keyCode: 0x31, modifiers: [.control, .option, .command], character: " "),
            .accept(ShortcutBinding(keyCode: 0x31, modifiers: [.control, .option, .command], key: "Space"))
        )
        XCTAssertEqual(
            ShortcutRecorder.interpret(keyCode: 0x60, modifiers: [.command], character: "\u{F708}"),
            .accept(ShortcutBinding(keyCode: 0x60, modifiers: [.command], key: "F5"))
        )
    }

    func testShortcutsMacOSOrAppsUseNeedConfirmation() {
        let spotlight = ShortcutRecorder.interpret(keyCode: 0x31, modifiers: [.command], character: " ")
        guard case .confirmReserved(let binding, let reserved) = spotlight else { return XCTFail("\(spotlight)") }
        XCTAssertEqual(reserved.owner, .macOS)
        XCTAssertTrue(reserved.warning(for: binding).contains("⌘Space"))

        let copy = ShortcutRecorder.interpret(keyCode: 0x08, modifiers: [.command], character: "c")
        guard case .confirmReserved(_, let copyOwner) = copy else { return XCTFail("\(copy)") }
        XCTAssertEqual(copyOwner.owner, .apps)

        XCTAssertNil(ReservedShortcut.match(.suggested))
        XCTAssertEqual(
            ShortcutRecorder.interpret(keyCode: ShortcutKeys.space, modifiers: [.option], character: " "),
            .accept(.suggested)
        )
    }

    // spec[verify onboarding.shortcut.default+2]
    func testTakingAPasteShortcutRequiresConfirmation() {
        for modifiers: ShortcutModifiers in [[.command], [.command, .shift], [.command, .option, .shift]] {
            let outcome = ShortcutRecorder.interpret(keyCode: ShortcutKeys.v, modifiers: modifiers, character: "v")
            guard case .confirmReserved(let binding, let reserved) = outcome else {
                return XCTFail("No paste warning for \(modifiers)")
            }
            XCTAssertFalse(binding.sameKeys(as: .suggested))
            XCTAssertEqual(reserved.owner, .apps)
            XCTAssertTrue(reserved.warning(for: binding).contains(binding.displayString))
            XCTAssertTrue(reserved.purpose.contains("Paste"))
        }
    }

    // spec[verify onboarding.shortcut.default+2]
    func testPasteWarningsFollowTheRecordedLetterOnDvorak() {
        // Dvorak places V on the US period key and K on the US V key.
        for modifiers: ShortcutModifiers in [[.command], [.command, .shift], [.command, .option, .shift]] {
            XCTAssertEqual(
                ShortcutRecorder.interpret(keyCode: ShortcutKeys.v, modifiers: modifiers, character: "k"),
                .accept(ShortcutBinding(keyCode: ShortcutKeys.v, modifiers: modifiers, key: "K"))
            )
            let dvorak = ShortcutRecorder.interpret(keyCode: 0x2F, modifiers: modifiers, character: "v")
            guard case .confirmReserved(let binding, let reserved) = dvorak else {
                XCTFail("No paste warning for \(modifiers) on Dvorak")
                continue
            }
            XCTAssertEqual(binding.keyCode, 0x2F)
            XCTAssertEqual(binding.key, "V")
            XCTAssertTrue(reserved.purpose.contains("Paste"))
        }
    }

    func testReservedKeysFallBackToTheKeyCodeWithoutALayoutLabel() {
        for entry in ReservedShortcut.all {
            let expected = ShortcutBinding(keyCode: entry.keyCode, modifiers: entry.modifiers)
            XCTAssertEqual(
                ShortcutRecorder.interpret(keyCode: entry.keyCode, modifiers: entry.modifiers, character: nil),
                .confirmReserved(expected, entry)
            )
        }
    }

    // MARK: Registration

    /// Stands in for Carbon, which knows a shortcut by key code and modifiers only: it
    /// refuses the keys it is told to, and keys this process already holds.
    private final class FakeRegistrar {
        struct Keys: Hashable {
            var keyCode: UInt32
            var modifiers: UInt32
            init(_ binding: ShortcutBinding) {
                keyCode = binding.keyCode
                modifiers = binding.modifiers.rawValue
            }
        }

        private var refusedKeys: [Keys: ShortcutRegistrationFailure] = [:]
        private(set) var registered: ShortcutBinding?
        private(set) var attempts: [ShortcutBinding] = []

        func refuse(_ binding: ShortcutBinding, _ failure: ShortcutRegistrationFailure) {
            refusedKeys[Keys(binding)] = failure
        }

        /// Registers the new keys first, then releases the old ones, as `GlobalHotkey` does.
        func replace(_ binding: ShortcutBinding) -> ShortcutRegistrationFailure? {
            attempts.append(binding)
            if let failure = refusedKeys[Keys(binding)] { return failure }
            if let registered, Keys(registered) == Keys(binding) { return .inUse }
            registered = binding
            return nil
        }

        func clear() { registered = nil }

        func apply(_ setting: PanelShortcutSetting, to state: inout PanelShortcutState) {
            state.apply(setting, replace: replace, clear: clear)
        }
    }

    // spec[verify onboarding.shortcut.default+2] spec[verify onboarding.shortcut.launcher]
    func testLaunchWithoutAChoiceDoesNotRegisterAnything() {
        let carbon = FakeRegistrar()
        var state = PanelShortcutState(setting: .default)
        carbon.apply(state.setting, to: &state)
        XCTAssertEqual(carbon.attempts, [])
        XCTAssertNil(state.active)
        XCTAssertNil(state.openingChord)
        XCTAssertEqual(state.toolTip(base: "Vapor"), "Vapor")
    }

    func testLaunchRegistersTheStoredShortcut() {
        let carbon = FakeRegistrar()
        var state = PanelShortcutState(setting: .suggested)
        carbon.apply(state.setting, to: &state)
        XCTAssertEqual(state.active, .suggested)
        XCTAssertNil(state.failure)
        XCTAssertEqual(carbon.registered, .suggested)
    }

    func testAChangeTakesEffectWithoutARestart() {
        let carbon = FakeRegistrar()
        var state = PanelShortcutState(setting: .suggested)
        carbon.apply(.suggested, to: &state)
        carbon.apply(.binding(optionCommandK), to: &state)
        XCTAssertEqual(carbon.registered, optionCommandK)
        XCTAssertEqual(state.active, optionCommandK)
        XCTAssertEqual(state.setting, .binding(optionCommandK))
        XCTAssertNil(state.failure)
    }

    func testARefusedShortcutKeepsThePreviousOneWorkingAndStored() {
        let carbon = FakeRegistrar()
        carbon.refuse(optionCommandK, .inUse)
        var state = PanelShortcutState(setting: .suggested)
        carbon.apply(.suggested, to: &state)
        carbon.apply(.binding(optionCommandK), to: &state)

        XCTAssertEqual(carbon.registered, .suggested)
        XCTAssertEqual(state.active, .suggested)
        XCTAssertEqual(state.setting, .suggested, "a refused shortcut is not stored")
        let failure = try? XCTUnwrap(state.failure)
        XCTAssertEqual(failure?.attempted, optionCommandK)
        XCTAssertEqual(failure?.kept, .suggested)
        XCTAssertTrue(failure?.message.contains("⌘⌥K") == true)
        XCTAssertTrue(failure?.message.contains("⌥Space") == true)
        XCTAssertTrue(state.toolTip(base: "Vapor").contains("⌥Space"))
    }

    // spec[verify onboarding.shortcut.failure+3]
    func testARefusedShortcutAtLaunchIsReportedWithNothingKept() {
        let carbon = FakeRegistrar()
        carbon.refuse(.suggested, ShortcutRegistrationFailure(status: -9878))
        var state = PanelShortcutState(setting: .suggested)
        carbon.apply(state.setting, to: &state)

        XCTAssertNil(state.active)
        XCTAssertNil(state.openingChord)
        XCTAssertEqual(state.failure?.reason, .inUse)
        XCTAssertNil(state.failure?.kept)
        XCTAssertEqual(state.shownBinding, .suggested, "Settings names the shortcut that failed")
        XCTAssertTrue(state.toolTip(base: "Vapor").contains("couldn't register ⌥Space"))
    }

    func testAWorkingShortcutClearsAnEarlierFailure() {
        let carbon = FakeRegistrar()
        carbon.refuse(.suggested, .inUse)
        var state = PanelShortcutState(setting: .suggested)
        carbon.apply(state.setting, to: &state)
        carbon.apply(.binding(optionCommandK), to: &state)
        XCTAssertNil(state.failure)
        XCTAssertEqual(state.active, optionCommandK)
    }

    func testTheSameKeysWithAnotherLabelRegisterNothing() {
        // The V key recorded under another layout carries another label but the same keys.
        let carbon = FakeRegistrar()
        let original = ShortcutBinding(keyCode: ShortcutKeys.v, modifiers: [.command, .shift])
        var state = PanelShortcutState(setting: .binding(original))
        carbon.apply(state.setting, to: &state)
        let relabeled = original.relabeled("М")
        carbon.apply(.binding(relabeled), to: &state)
        XCTAssertNil(state.failure)
        XCTAssertEqual(carbon.attempts, [original], "no second registration")
        XCTAssertEqual(state.active?.key, "М")
        XCTAssertEqual(state.setting, .binding(relabeled))
        carbon.apply(.binding(original), to: &state)
        XCTAssertNil(state.failure)
        XCTAssertEqual(carbon.attempts, [original])
    }

    func testRefusedSuggestionKeepsTheChosenShortcut() {
        let carbon = FakeRegistrar()
        var state = PanelShortcutState(setting: .binding(optionCommandK))
        carbon.apply(state.setting, to: &state)
        carbon.refuse(.suggested, .invalid)
        carbon.apply(.suggested, to: &state)
        XCTAssertEqual(carbon.registered, optionCommandK)
        XCTAssertEqual(state.setting, .binding(optionCommandK))
        XCTAssertEqual(state.failure?.attempted, .suggested)
        XCTAssertEqual(state.failure?.kept, optionCommandK)
    }

    func testChoosingTheActiveShortcutAgainRegistersNothing() {
        let carbon = FakeRegistrar()
        var state = PanelShortcutState(setting: .suggested)
        carbon.apply(.suggested, to: &state)
        carbon.apply(.suggested, to: &state)
        XCTAssertEqual(carbon.attempts, [.suggested])
    }

    func testTurningItOffUnregistersAndIsStored() {
        let carbon = FakeRegistrar()
        var state = PanelShortcutState(setting: .suggested)
        carbon.apply(.suggested, to: &state)
        carbon.apply(.off, to: &state)
        XCTAssertNil(carbon.registered)
        XCTAssertEqual(state.setting, .off)
        XCTAssertNil(state.active)
        XCTAssertEqual(state.toolTip(base: "Vapor"), "Vapor")
        carbon.apply(.suggested, to: &state)
        XCTAssertEqual(carbon.registered, .suggested)
    }

    func testRegistrationStatusesMapToReasons() {
        XCTAssertEqual(ShortcutRegistrationFailure(status: -9878), .inUse)
        XCTAssertEqual(ShortcutRegistrationFailure(status: -9879), .invalid)
        XCTAssertEqual(ShortcutRegistrationFailure(status: -50), .status(-50))
    }

    // MARK: Copy

    func testShortcutCopyFollowsTheWritingRules() {
        var lines: [String] = [
            ShortcutRecorder.Rejection.needsModifier(ShortcutBinding(keyCode: 0x28, modifiers: [.shift])).message,
        ]
        for reserved in ReservedShortcut.all {
            lines.append(reserved.warning(for: ShortcutBinding(keyCode: reserved.keyCode, modifiers: reserved.modifiers)))
        }
        for reason in [ShortcutRegistrationFailure.inUse, .invalid, .unavailable, .status(-1)] {
            for kept in [ShortcutBinding?.none, .suggested] {
                lines.append(PanelShortcutFailure(attempted: optionCommandK, reason: reason, kept: kept).message)
            }
        }
        lines.append(PanelShortcutState(setting: .suggested, active: .suggested).toolTip(base: "Vapor"))
        for line in lines {
            XCTAssertFalse(line.contains("\u{2014}"), line)
            XCTAssertFalse(line.contains("!"), line)
            // Carbon gives no error when another app holds the keys, so copy never blames one.
            XCTAssertFalse(line.contains("Another app"), line)
            for word in ["simply", "just", "easily", "seamless", "now", "still", "no longer"] {
                XCTAssertNil(line.range(of: "\\b\(word)\\b", options: [.regularExpression, .caseInsensitive]), line)
            }
        }
    }
}
