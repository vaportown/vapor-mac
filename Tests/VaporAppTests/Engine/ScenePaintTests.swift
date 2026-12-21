// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import AppKit
import QuartzCore
import SwiftUI
import XCTest
@testable import VaporApp

@MainActor
final class ScenePaintTests: XCTestCase {
    func testNestedLetteringMustPaintEvenWhenAccessibilityIsReady() throws {
        let app = NSApplication.shared
        let previous = app.activationPolicy()
        if previous != .prohibited { _ = app.setActivationPolicy(.prohibited) }
        defer { if previous != .prohibited { _ = app.setActivationPolicy(previous) } }
        guard app.activationPolicy() == .prohibited else { return XCTFail("Expected a hidden process.") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("scene-reply.png")
        let size = CGSize(width: 380, height: 260)
        try SnapshotRenderer.renderPNG(view: Color.white, to: url, size: size) { root in
            let view = VaporSceneView(frame: CGRect(x: 24, y: 41, width: 300, height: 70))
            root.addSubview(view)
            view.palette = VaporSceneAppearance(paper: .white, ink: .black)
            let box = view.bounds
            let base = VaporScene.Node(id: "paper", rect: box, clip: box, style: .background)
            let reply = VaporScene.Node(id: "response", rect: CGRect(x: 12, y: 8, width: 262, height: 25),
                                        clip: box, style: .body, text: "A first proof for the book.", role: .text)
            var builder = VaporScene.FrameBuilder()
            view.apply(try XCTUnwrap(builder.publish([base, reply], size: box.size)))
            let clip = try XCTUnwrap(view.slots[reply.id]?.clip)
            @MainActor func hideText(_ hidden: Bool) {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                clip.isHidden = hidden
                CATransaction.commit()
                CATransaction.flush()
            }
            hideText(true)
            XCTAssertNotNil(view.slots[reply.id]?.layout)
            XCTAssertNotNil(view.slots[reply.id]?.element)
            XCTAssertThrowsError(try SnapshotRenderer.writePNG(root, to: url, size: size)) { error in
                XCTAssertTrue(error.localizedDescription.contains("No visible lettering"))
            }
            hideText(false)
            XCTAssertFalse(try XCTUnwrap(root.window).isVisible)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }
}
#endif
