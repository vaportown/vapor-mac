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
    /// Mount through SwiftUI like the reader. A subview added directly to
    /// NSHostingView can have an accessibility tree but no composited layer.
    private struct Reader: NSViewRepresentable {
        func makeNSView(context: Context) -> VaporSceneView { VaporSceneView(frame: .zero) }
        func updateNSView(_ view: VaporSceneView, context: Context) {}
    }

    private func withHiddenApp(_ run: () throws -> Void) throws {
        let app = NSApplication.shared
        let previous = app.activationPolicy()
        if previous != .prohibited { _ = app.setActivationPolicy(.prohibited) }
        defer { if previous != .prohibited { _ = app.setActivationPolicy(previous) } }
        guard app.activationPolicy() == .prohibited else { return XCTFail("Expected a hidden process.") }
        try run()
    }

    private struct Route: View {
        let store: PoolStore
        var support = SessionSceneSupport()

        var body: some View {
            Text(verbatim: support.permits(store) ? "Scene" : "Full record")
        }
    }

    func testOnlyTheMatchingSnapshotUsesTheSceneWithSwiftUIAccessibilityEnabled() throws {
        try withHiddenApp {
            let fixture = try SnapshotRenderer.SceneFixture(count: 1)
            defer { fixture.close() }
            let other = try SnapshotRenderer.SceneFixture(count: 1)
            defer { other.close() }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
            defer { try? FileManager.default.removeItem(at: url) }
            let host = VStack {
                Route(store: fixture.store).accessibilityIdentifier("ordinary")
                VStack {
                    Route(store: fixture.store).accessibilityIdentifier("matching")
                    Route(store: other.store).accessibilityIdentifier("unrelated")
                    Route(store: fixture.store).environment(\.layoutDirection, .rightToLeft)
                        .accessibilityIdentifier("mirrored")
                }.environment(\.sessionSceneSnapshot, fixture)
            }.environment(\.accessibilityEnabled, true)
            try SnapshotRenderer.renderPNG(view: host, to: url, size: CGSize(width: 390, height: 300)) { root in
                for id in ["ordinary", "matching", "unrelated", "mirrored"] {
                    _ = try SnapshotRenderer.element(in: root, id: id, text: id == "matching" ? "Scene" : "Full record")
                }
            }
        }
    }

    func testNestedLetteringMustPaintEvenWhenAccessibilityIsReady() throws {
        try withHiddenApp { try checkNestedLettering() }
    }

    private func checkNestedLettering() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("scene-live.png")
        let size = CGSize(width: 380, height: 260)
        let host = Color.white.overlay(alignment: .topLeading) {
            Reader().frame(width: 300, height: 70).padding(.leading, 24).padding(.top, 41)
        }
        try SnapshotRenderer.renderPNG(view: host, to: url, size: size) { root in
            let view = try XCTUnwrap(SnapshotRenderer.flushScenes(in: root).first)
            XCTAssertEqual(view.convert(view.bounds, to: root), CGRect(x: 24, y: 41, width: 300, height: 70))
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
            // A valid answer alone cannot stand in for the chapter above it.
            let incomplete = folder.appendingPathComponent("scene-reply.png")
            XCTAssertThrowsError(try SnapshotRenderer.writePNG(root, to: incomplete, size: size)) { error in
                XCTAssertTrue(error.localizedDescription.contains("for chapter"))
            }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }
}
#endif
