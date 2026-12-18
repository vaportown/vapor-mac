// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import AppKit
import SwiftUI
import VaporMacCore
import VaporUI
import XCTest
@testable import VaporApp

@MainActor final class MissionGridKeyboardTests: XCTestCase {
    // spec[verify session.grid.context-menu+2]
    func testDismissalOnlyWithdrawsTheMenuForItsOriginalCell() throws {
        let overlay = VaporOverlayCoordinator()
        let subject = "mission/guides@studio"
        overlay.keyboardContextMenuID = "main.session." + subject
        overlay.dismissGridActions(subject)
        XCTAssertEqual(overlay.keyboardContextMenuID, "main.session." + subject)
        overlay.keyboardContextMenuID = subject
        overlay.dismissGridActions(subject)
        XCTAssertNil(overlay.keyboardContextMenuID)
    }

    // spec[verify list.one] spec[verify ui.focus.navigation]
    func testReachPausedMissionFromTheSessionGrid() throws {
        let app = NSApplication.shared
        _ = app.setActivationPolicy(.prohibited)
        XCTAssertEqual(app.activationPolicy(), .prohibited)
        VaporFonts.register()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [EditedMissionRead.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let now: UInt64 = 1_765_000_600
        let draft = "Check the sample before sending."
        let tasks = SnapshotRenderer.gridTasks(count: 24, nowSecs: now)
        let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: tasks, dispatchPrompt: draft,
                                               mode: .local(.defaultLocal), session: session)
        store.state.hosts = [HostSummary(hostId: "studio", name: "Studio", online: true, lastSeenSecs: now,
                                         projectCount: 1, activeTasks: tasks.count)]
        let controller = MainWindowController(store: store, managesActivationPolicy: false,
                                              canCheckForUpdates: { false }, onCheckForUpdates: {}, onQuit: {})
        let model = controller.model
        let loader = Task { @MainActor in
            await model.missionGrid.load(MissionGridScope(store)) { _, _ in
                let record = String(decoding: EditedMissionRead.record(saved: true), as: UTF8.self)
                return try MissionWire.decode(MissionPage.self, from: Data("""
                    {"host":"studio","missions":[\(record)],"next_cursor":null}
                    """.utf8))
            }
        }
        defer { loader.cancel() }
        let deadline = ContinuousClock.now + .seconds(3)
        while model.missionGrid.rows.isEmpty, ContinuousClock.now < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        let target = try XCTUnwrap(model.missionGrid.rows.first?.gridKey)
        let view = MainWindowView(store: store, model: model, overlayCoordinator: controller.overlayCoordinator,
                                  canCheckForUpdates: false, onCheckForUpdates: {}, onQuit: {})
            .environment(\.accessibilityEnabled, true)
            .transaction { $0.disablesAnimations = true }
        let size = CGSize(width: 1120, height: 780)
        let folder = ProcessInfo.processInfo.environment["VLINT_WALK_DIR"].map { URL(fileURLWithPath: $0) }
        let scratch = temporarySnapshotURL()
        let card = "vapor.grid.mission.studio.guides"
        try SnapshotRenderer.renderPNG(view: view, to: folder?.appendingPathComponent("mission-open.png") ?? scratch,
                                       size: size) { host in
            let window = try XCTUnwrap(host.window)
            XCTAssertFalse(window.isVisible)
            controller.bindGrid(in: window)
            @MainActor func press(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) throws {
                let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                    timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: text,
                    charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
                XCTAssertNil(controller.handleKeyDown(event, in: window))
            }
            @MainActor func waitFor(_ identifier: String, inScroll: Bool = false) throws {
                do {
                    _ = try SnapshotRenderer.element(in: host, id: identifier, inScroll: inScroll, timeout: .seconds(5))
                } catch {
                    if let folder {
                        try SnapshotRenderer.writePNG(host, to: folder.appendingPathComponent("missing-\(identifier).png"), size: size)
                    }
                    XCTFail(error.localizedDescription)
                    throw error
                }
            }
            @MainActor func capture(_ file: String, showing identifier: String) throws {
                try waitFor(identifier, inScroll: true)
                if let folder {
                    try SnapshotRenderer.writePNG(host, to: folder.appendingPathComponent(file), size: size)
                }
            }
            try press(45, "n", .command)
            try waitFor("vapor.prompt.browse")
            try press(MainWindowKeys.escapeKey, "\u{1b}")
            XCTAssertFalse(window.firstResponder is VaporComposerTextView)
            _ = try SnapshotRenderer.element(in: host, id: card, excluding: "vapor.prompt.browse", timeout: .seconds(5))
            try press(MainWindowKeys.downArrow, "\u{f701}")
            XCTAssertEqual(model.focusedMission(store), target)
            XCTAssertNil(model.selection)
            XCTAssertNil(model.panelSelection)
            try capture("mission-focus.png", showing: card)

            // Simulate a menu request waiting on a delayed row anchor.
            controller.overlayCoordinator.keyboardContextMenuID = target.subject
            try press(MainWindowKeys.escapeKey, "\u{1b}")
            XCTAssertNil(model.focusedMission(store))
            XCTAssertEqual(model.pane, .sessions)
            try capture("mission-clear.png", showing: card)
            XCTAssertNil(controller.overlayCoordinator.keyboardContextMenuID)
            XCTAssertFalse(controller.overlayCoordinator.isMenuOpen)

            try press(MainWindowKeys.downArrow, "\u{f701}")
            try press(MainWindowKeys.downArrow, "\u{f701}")
            let firstSession = try XCTUnwrap(model.navigationRows(store).dropFirst().first?.first)
            XCTAssertEqual(model.selection, firstSession)
            XCTAssertNil(model.focusedMission(store))
            try capture("mission-session.png", showing: "vapor.grid.cell." + firstSession)

            try press(MainWindowKeys.upArrow, "\u{f700}")
            XCTAssertEqual(model.focusedMission(store), target)
            try press(119, "\u{f72b}")
            let last = try XCTUnwrap(model.navigationRows(store).last?.last)
            XCTAssertEqual(model.selection, last)
            try capture("mission-end.png", showing: "vapor.grid.cell." + last)
            try press(115, "\u{f729}")
            XCTAssertEqual(model.focusedMission(store), target)
            try capture("mission-home.png", showing: card)
            try press(MainWindowKeys.returnKey, "\r")
            XCTAssertEqual(model.pane, .mission(target))
            _ = try SnapshotRenderer.element(in: host, text: "Check the guide.", timeout: .seconds(5))
            _ = try SnapshotRenderer.element(in: host, text: "Edit brief", enabled: true, timeout: .seconds(5))
            XCTAssertNil(model.selection)
            XCTAssertNil(model.panelSelection)
            XCTAssertEqual(store.dispatchPrompt, draft)
            XCTAssertNil(store.lastDispatch)
            XCTAssertTrue(store.visiblePendingDispatches.isEmpty)
            XCTAssertFalse(window.isVisible)
        }
    }
}
#endif
