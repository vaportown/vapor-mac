// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import AppKit
import SwiftUI
import XCTest
import VaporUI
@testable import VaporApp

@MainActor
enum SessionMissionWalk {
    // spec[verify mission.keep.no-copy]
    // spec[verify mission.domain.prompt-into]
    static func exercise(width: CGFloat, images: URL?) async throws {
        let fixture = SessionMissionFixture()
        let editor = try fixture.make()
        var open = true
        let view = SessionMissionControl(editor: editor, current: { open }, close: { open = false })
            .frame(maxWidth: MainWindowMetrics.readableWidth, alignment: .leading)
            .padding(.horizontal, MainWindowMetrics.detailPadding)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(VaporTheme.panelBg)
            .environment(\.scenePhase, .active)
            .environment(\.accessibilityEnabled, true)
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        let frame = NSRect(x: 0, y: 0, width: width, height: 210)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: SnapshotRenderer.snapshotAppearance)
        window.contentView = host
        defer { window.contentView = nil }
        host.frame = frame
        host.layoutSubtreeIfNeeded()

        func press(_ name: String) throws {
            let control = try SnapshotRenderer.element(in: host, id: "vapor.session.mission." + name, enabled: true)
            XCTAssertTrue(control.accessibilityPerformPress?() == true)
        }
        func wait(_ ready: () -> Bool) async throws {
            let until = ContinuousClock.now + .seconds(3)
            while !ready(), ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(ready())
        }
        func capture(_ name: String) throws {
            guard let images else { return }
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            try SnapshotRenderer.writePNG(host, to: images.appendingPathComponent(name), size: frame.size)
        }

        try await wait { editor.canKeep }
        XCTAssertTrue(fixture.keepIDs.isEmpty)
        try press("keep")
        try await wait { editor.acceptsPrompt }
        XCTAssertEqual(fixture.keepIDs.count, 1)
        XCTAssertTrue(fixture.sends.isEmpty)
        func prompt() -> NSTextField? {
            host.layoutSubtreeIfNeeded()
            return SnapshotRenderer.visibleTextField(in: host, placeholder: "New work in this Mission")
        }
        try await wait { prompt() != nil }
        let field = try XCTUnwrap(prompt())
        XCTAssertTrue(window.makeFirstResponder(field))
        let input = try XCTUnwrap(field.currentEditor() as? NSTextView)
        input.insertText("Compare the two release notes.", replacementRange: input.selectedRange())
        XCTAssertTrue(window.makeFirstResponder(nil))
        try await wait { editor.draft == "Compare the two release notes." }
        fixture.failSend = true
        try press("start")
        try await wait { editor.problem == .send }
        XCTAssertEqual(editor.pending?.id, try fixture.submittedID())
        XCTAssertEqual(editor.draft, "Compare the two release notes.")
        _ = try SnapshotRenderer.element(in: host, id: "vapor.session.mission.problem")
        if width == 320 { try capture("mission-keep-unconfirmed.png") }

        fixture.result = "planned"
        try press("check")
        try await wait { editor.receipt?.progress == .waiting }
        _ = try SnapshotRenderer.element(in: host, id: "vapor.session.mission.receipt")
        if width > 320 { try capture("mission-keep-waiting.png") }
        fixture.result = "ok"
        try press("check")
        try await wait { editor.receipt?.progress == .started }
        XCTAssertEqual(fixture.sends.count, 1)
        XCTAssertEqual(editor.receipt?.id, try fixture.submittedID())
        XCTAssertTrue(editor.draft.isEmpty)
        try press("back")
        XCTAssertFalse(open)
        XCTAssertFalse(window.isVisible)
    }
}
#endif
