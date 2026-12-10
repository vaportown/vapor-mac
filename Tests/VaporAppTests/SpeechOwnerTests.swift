// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
import VaporMacCore
@testable import VaporApp

/// The owner check and the composer's own teardown. CI only.
@MainActor
final class SpeechOwnerTests: XCTestCase {
    func testTheMicrophoneOpensOnlyForAKeyWindowThatIsOnScreen() {
        let ready = SpeechOwnerWindow(isKey: true, isVisible: true, isUnoccluded: true, hasScreen: true)
        XCTAssertTrue(ready.allowsCapture)
        var covered = ready
        covered.isUnoccluded = false
        XCTAssertFalse(covered.allowsCapture, "ordered in but fully covered or on a hidden space")
        var offScreen = ready
        offScreen.hasScreen = false
        XCTAssertFalse(offScreen.allowsCapture, "isVisible alone is not on screen")
        var notKey = ready
        notKey.isKey = false
        XCTAssertFalse(notKey.allowsCapture)
        XCTAssertFalse(SpeechOwnerWindow(nil).allowsCapture)
    }

    func testAWindowNeverOrderedInIsNotAnOwner() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: true)
        XCTAssertFalse(SpeechOwnerWindow(window).allowsCapture)
    }

    func testTheComposersTeardownUnregistersIt() {
        var unregistered: [(UUID, UUID)] = []
        var speech = ComposerSpeech()
        speech.onUnregister = { unregistered.append(($0, $1)) }
        var text = ""
        let area = VaporComposerTextArea(
            text: Binding(get: { text }, set: { text = $0 }), placeholder: "", isEnabled: true, focusRequest: 0,
            onFocusChange: { _ in }, onSubmit: {}, onAttach: { _ in }, onNotice: { _ in },
            onWidthChange: { _ in }, onDropTargetChange: { _ in }, speech: speech)
        let coordinator = VaporComposerTextArea.Coordinator(area)
        let token = UUID()
        coordinator.speechRegistration = token
        VaporComposerTextArea.dismantleNSView(VaporComposerScrollView(), coordinator: coordinator)
        XCTAssertEqual(unregistered.count, 1)
        XCTAssertEqual(unregistered.first?.0, speech.composerID)
        XCTAssertEqual(unregistered.first?.1, token)
        XCTAssertNil(coordinator.speechRegistration)
        VaporComposerTextArea.dismantleNSView(VaporComposerScrollView(), coordinator: coordinator)
        XCTAssertEqual(unregistered.count, 1, "once only")
    }
}
