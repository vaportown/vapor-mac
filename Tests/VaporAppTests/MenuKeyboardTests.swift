// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
import VaporMacCore
@testable import VaporUI
@testable import VaporApp

@MainActor
final class MenuKeyboardTests: XCTestCase {
    // spec[verify ui.focus.navigation] spec[verify ui.focus.touch]
    func testPanelKeysUseTheDisplayedAxisAndCurrentAvailableChoices() {
        let ids = ["forum", "music", "notes"]
        func move(_ key: KeyEquivalent, _ from: String, axis: Axis = .horizontal, rtl: Bool = false) -> String? {
            PanelChoice.destination(key, from: from, in: ids, axis: axis, rtl: rtl)
        }
        XCTAssertEqual(move(.rightArrow, "forum"), "music")
        XCTAssertEqual(move(.leftArrow, "forum", rtl: true), "music")
        XCTAssertEqual(move(.rightArrow, "notes"), "notes")
        XCTAssertNil(move(.downArrow, "forum"))
        XCTAssertNil(move(.leftArrow, "forum", axis: .vertical))
        XCTAssertEqual(move(.downArrow, "forum", axis: .vertical, rtl: true), "music")
        XCTAssertEqual(move(.upArrow, "notes", axis: .vertical), "music")
        XCTAssertEqual(move(.home, "notes"), "forum")
        XCTAssertEqual(move(.end, "forum", axis: .vertical), "notes")
        XCTAssertNil(move(.rightArrow, "removed"))
        XCTAssertNil(move(.return, "music"))
        XCTAssertNil(move(.space, "music"))
        XCTAssertNil(PanelChoice.destination(.home, from: "forum", in: [], axis: .vertical, rtl: false))
        XCTAssertEqual(PanelChoice.height(touch: true, compact: 30), 44)
        XCTAssertEqual(PanelChoice.height(touch: false, compact: 30), 30)
    }

    func testPanelKeysRespectMenuOwnershipAndNeverOpenAnAppOnRepeat() {
        func press(_ key: KeyEquivalent, from id: String = "forum", flags: EventModifiers = [],
                   repeated: Bool = false, active: Bool = true, menuOpen: Bool = false) -> PanelChoice.Response {
            PanelChoice.response(key, from: id, in: ["forum", "notes"], axis: .vertical, rtl: false,
                                 modifiers: flags, repeated: repeated, active: active, menuOpen: menuOpen)
        }
        XCTAssertEqual(press(.downArrow, repeated: true), .move("notes"))
        XCTAssertEqual(press(.upArrow), .consume)
        XCTAssertEqual(press(.downArrow, flags: .command), .ignore)
        XCTAssertEqual(press(.downArrow, active: false), .ignore)
        XCTAssertEqual(press(.return, menuOpen: true), .ignore)
        XCTAssertEqual(press(.space, from: "removed"), .ignore)
        XCTAssertEqual(press(.return, repeated: true), .consume)
        XCTAssertEqual(press(.space), .activate)
        XCTAssertEqual(press(.return), .activate)
    }

    private func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                      windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                                      isARepeat: false, keyCode: code))
    }

    func testFocusedControlKeepsNavigationUntilFocusActuallyMoves() throws {
        let menus = VaporOverlayCoordinator()
        let first = UUID(), next = UUID()
        XCTAssertFalse(menus.routesToControl(try key(124)))
        menus.selectorFocus(first, active: true)
        menus.selectorFocus(next, active: true)
        menus.selectorFocus(first, active: false)
        for code: UInt16 in [36, 76, 49, 115, 119, 123, 124, 125, 126] {
            XCTAssertTrue(menus.routesToControl(try key(code, .numericPad)))
        }
        XCTAssertFalse(menus.routesToControl(try key(124, .command)))
        XCTAssertFalse(menus.routesToControl(try key(53)))
        menus.selectorFocus(next, active: false)
        XCTAssertFalse(menus.routesToControl(try key(124)))
    }

    func testSearchKeepsTextEditingAndRestoresItsKeyboardOwnerOnce() throws {
        let menus = VaporOverlayCoordinator()
        var actions = 0, trigger = 0, prompt = 0
        let row = VaporMenuItem(id: "a", title: "One") { actions += 1 }
        menus.onSearchMenuDismiss = { prompt += 1 }
        menus.open(id: "hosts", anchorRect: .zero, items: [row], search: VaporMenuSearch(
            placeholder: "Search", emptyText: "Empty", items: { $0.isEmpty ? [row] : [] }))
        menus.restoreTrigger = { trigger += 1 }
        for code: UInt16 in [49, 115, 119, 123, 124] {
            let event = try key(code)
            XCTAssertFalse(menus.handleKeyDown(event))
            XCTAssertTrue(menus.routesToControl(event))
        }
        XCTAssertFalse(menus.handleKeyDown(try key(125, .shift)))
        XCTAssertTrue(menus.handleKeyDown(try key(36, .command)))
        XCTAssertTrue(menus.handleHardwareKey(.return, modifiers: .shift))
        XCTAssertTrue(menus.isMenuOpen)
        menus.query = "none"
        XCTAssertNil(menus.highlightedIndex)
        XCTAssertTrue(menus.handleHardwareKey(.return))
        XCTAssertTrue(menus.handleKeyDown(try key(53)))
        XCTAssertFalse(menus.handleKeyDown(try key(53)))
        XCTAssertEqual(actions, 0)
        XCTAssertEqual(trigger, 1)
        XCTAssertEqual(prompt, 0)
        XCTAssertEqual(menus.query, "")
    }

    func testMenuBoundariesWrapAndCommitOnlyTheVisibleHighlight() throws {
        let menus = VaporOverlayCoordinator()
        var actions: [Int] = []
        let items = (0..<12).map { i in
            VaporMenuItem(id: String(i), title: "Host", isSelected: i == 6) { actions.append(i) }
        }
        menus.open(id: "hosts", anchorRect: .zero, items: items)
        XCTAssertEqual(menus.highlightedIndex, 6)
        XCTAssertTrue(menus.handleKeyDown(try key(119)))
        XCTAssertEqual(menus.highlightedIndex, 11)
        XCTAssertTrue(menus.handleKeyDown(try key(125, [.numericPad, .function])))
        XCTAssertEqual(menus.highlightedIndex, 0)
        XCTAssertTrue(menus.handleKeyDown(try key(126)))
        XCTAssertEqual(menus.highlightedIndex, 11)
        XCTAssertTrue(menus.handleKeyDown(try key(115)))
        XCTAssertEqual(menus.highlightedIndex, 0)
        menus.highlightedIndex = nil
        XCTAssertTrue(menus.handleKeyDown(try key(36)))
        XCTAssertTrue(menus.isMenuOpen)
        XCTAssertTrue(menus.handleHardwareKey(.upArrow))
        XCTAssertTrue(menus.handleKeyDown(try key(76)))
        XCTAssertEqual(actions, [11])
        XCTAssertFalse(menus.isMenuOpen)
    }

    func testUnavailableModelDoesNotCommitOrReceiveNavigation() async throws {
        var preference = SessionModelPreference()
        let menus = VaporOverlayCoordinator()
        menus.showModelPicker(preference: Binding(get: { preference }, set: { preference = $0 })) { false }
        let picker = try XCTUnwrap(menus.modelPicker)
        await picker.refreshSupport()
        for key: KeyEquivalent in [.downArrow, .upArrow, .end, .rightArrow] {
            XCTAssertTrue(menus.handleHardwareKey(key))
            XCTAssertEqual(picker.highlighted, .auto)
            XCTAssertNil(picker.tier)
        }
        XCTAssertTrue(menus.handleHardwareKey(.return, modifiers: .command))
        XCTAssertTrue(menus.isMenuOpen)
        XCTAssertTrue(menus.handleHardwareKey(.escape))
        XCTAssertEqual(preference, SessionModelPreference())
    }

    func testKeyboardCanLeaveTopicsWhileTheGridStillShowsProjects() {
        let choices = ["Projects", "Topics", "Latest"].map { VaporMiniSegmentedOption(id: $0, label: $0) }
        let loading = VaporMiniSegmented(selection: .constant("Projects"), options: choices, navigationSelection: "Topics")
        XCTAssertEqual(loading.navigationIndex, 1)
        for (key, expected) in [(KeyEquivalent.rightArrow, 2), (.leftArrow, 0), (.home, 0), (.end, 2)] {
            XCTAssertEqual(VaporSelectorKeys.index(key, from: loading.navigationIndex, count: 3, rtl: false), expected)
        }
        let smaller = VaporMiniSegmented(selection: .constant("Projects"), options: [choices[0], choices[2]],
                                         navigationSelection: "Topics")
        XCTAssertEqual(smaller.navigationIndex, 0)
    }

    func testSegmentsMoveByPhysicalDirectionWithoutWrapping() {
        for rtl in [false, true] {
            let forward: KeyEquivalent = rtl ? .leftArrow : .rightArrow
            let back: KeyEquivalent = rtl ? .rightArrow : .leftArrow
            XCTAssertEqual(VaporSelectorKeys.index(forward, from: 0, count: 3, rtl: rtl), 1)
            XCTAssertEqual(VaporSelectorKeys.index(forward, from: 2, count: 3, rtl: rtl), 2)
            XCTAssertEqual(VaporSelectorKeys.index(back, from: 0, count: 3, rtl: rtl), 0)
            XCTAssertEqual(VaporSelectorKeys.index(back, from: nil, count: 3, rtl: rtl), 2)
            XCTAssertEqual(VaporSelectorKeys.index(.end, from: 0, count: 3, rtl: rtl), 2)
            XCTAssertNil(VaporSelectorKeys.index(.downArrow, from: 1, count: 3, rtl: rtl))
            XCTAssertNil(VaporSelectorKeys.index(.home, from: nil, count: 0, rtl: rtl))
        }
    }

    private func row(_ id: String, host: String = "work", created: UInt64 = 100) -> TaskRecord {
        TaskRecord(id: id, prompt: "Sample", title: "Sample", provider: .codex, cwd: "/w",
                   project: "p", rexSession: "", state: .working, headline: "",
                   createdAtSecs: created, updatedAtSecs: 200, hostId: host)
    }

    // spec[verify platform.launch.mvp]
    func testMenuHandoffKeepsDraftAndWillNotOpenAnotherSession() throws {
        let original = row("shared")
        let store = SnapshotRenderer.makeStore(nowSecs: 1_799_222_400, tasks: [original], dispatchPrompt: "Unsent draft")
        let navigation = MenuSessionFocus()
        let frame = NSRect(x: 0, y: 0, width: 260, height: 96)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        let prompt = VaporComposerTextView(frame: frame)
        prompt.configureForComposer()
        prompt.string = store.dispatchPrompt
        window.contentView = prompt
        defer { window.contentView = nil }
        XCTAssertTrue(window.makeFirstResponder(prompt))
        store.browsingPromptHistory = true
        XCTAssertFalse(navigation.leavePrompt(store, window: window))
        store.browsingPromptHistory = false
        XCTAssertTrue(navigation.leavePrompt(store, window: window))
        XCTAssertEqual(navigation.request?.closed, false)
        XCTAssertFalse(window.firstResponder === prompt)
        XCTAssertEqual(prompt.string, "Unsent draft")
        XCTAssertEqual(store.dispatchPrompt, "Unsent draft")
        XCTAssertFalse(window.isVisible)

        var opened: [String] = []
        store.onOpenMainWindow = { _, id in if let id { opened.append(id) } }
        let target = MenuSessionTarget(.task(original, key: "shared"))
        target.open(in: store, closed: false, recentLimit: TaskPresentation.recentLimit)
        XCTAssertEqual(opened, [original.hostIdentity])
        for task in [row("shared", host: "other"), row("shared", created: 180)] {
            store.state.tasks = [task]
            target.open(in: store, closed: false, recentLimit: TaskPresentation.recentLimit)
        }
        store.state.tasks = []
        target.open(in: store, closed: false, recentLimit: TaskPresentation.recentLimit)
        XCTAssertEqual(opened, [original.hostIdentity])
        XCTAssertTrue(window.makeFirstResponder(prompt))
        XCTAssertFalse(navigation.leavePrompt(store, window: window))
    }

    func testMenuUsesOnlyUnfoldedRowsAndFollowsIdentityAfterReorder() {
        let items = (0..<12).map { SessionListItem.task(row(String($0)), key: String($0)) }
        let closed = [SessionListSection(section: .done, items: items)]
        let shown = MenuSessionTarget.visible(closed, recentLimit: TaskPresentation.recentLimit)
        XCTAssertEqual(shown.count, TaskPresentation.recentLimit)
        XCTAssertEqual(MenuSessionTarget.move(.end, from: nil, in: shown), shown.last)
        XCTAssertEqual(MenuSessionTarget.move(.downArrow, from: shown.last, in: shown), shown.last)
        XCTAssertEqual(MenuSessionTarget.visible(closed, recentLimit: .max).count, items.count)
        let reordered = [shown[1], shown[0], shown[2]]
        XCTAssertEqual(MenuSessionTarget.move(.downArrow, from: shown[0], in: reordered), shown[2])
        XCTAssertNil(MenuSessionTarget.move(.upArrow, from: shown[0], in: []))
    }

    func testMenuKeysOpenTheNextPageAndEndReachesTheFinalClosedSession() {
        let items = (0..<40).map { SessionListItem.task(row(String($0)), key: String($0)) }
        let closed = [SessionListSection(section: .done, items: items)]
        var limit = TaskPresentation.recentLimit
        let last = MenuSessionTarget(items[limit - 1])
        let next = MenuSessionTarget.advance(.downArrow, from: last, in: closed, recentLimit: &limit)
        XCTAssertEqual(limit, TaskPresentation.recentLimit + MenuSessionTarget.pageSize)
        XCTAssertEqual(next, MenuSessionTarget(items[TaskPresentation.recentLimit]))
        XCTAssertEqual(MenuSessionTarget.advance(.upArrow, from: next, in: closed, recentLimit: &limit), last)
        XCTAssertEqual(limit, TaskPresentation.recentLimit + MenuSessionTarget.pageSize)
        XCTAssertEqual(MenuSessionTarget.advance(.end, from: last, in: closed, recentLimit: &limit), MenuSessionTarget(items[39]))
        XCTAssertEqual(limit, items.count)
        XCTAssertEqual(MenuSessionTarget.advance(.home, from: nil, in: closed, recentLimit: &limit), MenuSessionTarget(items[0]))
        XCTAssertEqual(limit, items.count)
    }
}
