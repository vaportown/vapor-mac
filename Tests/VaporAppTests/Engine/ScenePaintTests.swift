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

    // spec[verify session.timeline.live-history] spec[verify session.timeline.chapter-reader]
    func testReadALongAnswerAsTheChapterArrivesAndDisappears() throws {
        try withHiddenApp {
            let size = CGSize(width: 360, height: 400)
            // The paint verifier uses the checkpoint filename. Keep it intact
            // in ordinary test runs even without a journey output directory.
            let output: URL
            if let path = ProcessInfo.processInfo.environment["VLINT_WALK_DIR"], !path.isEmpty {
                output = URL(fileURLWithPath: path, isDirectory: true)
            } else {
                let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
                addTeardownBlock { try FileManager.default.removeItem(at: scratch) }
                output = scratch
            }
            try SnapshotRenderer.renderPNG(view: Reader().frame(width: size.width, height: size.height),
                                           to: temporarySnapshotURL(), size: size) { root in
                let view = try XCTUnwrap(SnapshotRenderer.flushScenes(in: root).first)
                let engine = VaporScene.Engine()
                engine.resize(size, surface: .reader)
                let result = (1...24).map { "Page \($0). I checked the illustration against the print proof and marked the crop lines." }
                    .joined(separator: "\n")
                var reader = VaporScene.Reader(id: "proof", epoch: 1, title: "Field guide",
                                               launchPrompt: "Check the illustrations.", latest: result,
                                               hasWindowHeader: true, speaker: "Codex")
                reader.responseText = .init(revision: 17, text: result, runs: [])
                @MainActor func paint() throws -> VaporScene.Frame {
                    engine.show(reader)
                    if let frame = engine.draw(card: { _ in nil }, measure: view.measure) { view.apply(frame) }
                    return try XCTUnwrap(view.scene)
                }
                @MainActor func capture(_ name: String) throws -> CGFloat {
                    let frame = try paint()
                    let row = try XCTUnwrap(frame.nodes.first { $0.id == "response" })
                    let depth = row.visibleRect.minY - row.rect.minY
                    XCTAssertGreaterThan(depth, 0)
                    XCTAssertFalse(frame.nodes.contains { $0.id == "reader.inspect" })
                    guard view.window?.isVisible == false, view.window?.isKeyWindow == false else {
                        throw SnapshotRenderer.failure("The reading check must stay offscreen.")
                    }
                    try SnapshotRenderer.writePNG(root, to: output.appendingPathComponent(name + ".png"),
                                                  size: size)
                    return depth
                }
                let point = CGPoint(x: 100, y: 100)
                _ = try paint()
                _ = engine.input(.scroll(point, -320))
                let before = try capture("reply-position")
                reader.chapter = "The printer has all 24 illustrations. The cover still needs a final crop check."
                reader.chapterTitle = "Illustrations"
                let after = try capture("reply-chapter")
                XCTAssertEqual(after, before, accuracy: 0.001)
                _ = engine.input(.scroll(point, 40))
                reader.chapter = ""
                reader.chapterTitle = nil
                let removed = try capture("reply-withdrawn")
                XCTAssertEqual(removed, before + 40, accuracy: 0.001)
                _ = engine.input(.scroll(point, -10_000))
                let top = try paint()
                XCTAssertTrue(top.nodes.contains { $0.id == "prompt" })
                XCTAssertFalse(top.nodes.contains { $0.id == "chapter" || $0.id == "chapter.title" })
                try SnapshotRenderer.writePNG(root, to: output.appendingPathComponent("reply-start.png"),
                                              size: size)

                // A second conversation starts at its summary. The whole
                // opening request remains above it, including the last line.
                let checklist = (1...26).map { "Plate \($0). Check the caption." }
                let brief = (["Review the field guide."] + checklist + ["Confirm the two changes."]).joined(separator: "\n")
                reader = .init(id: "plates", epoch: 2, title: "Field guide", launchPrompt: brief,
                               chapter: "Two captions needed new names.", latest: "Updated plates 7 and 12.",
                               hasWindowHeader: true, speaker: "Codex", sourceLabel: "Summary",
                               chapterTitle: "Corrected captions for the night heron and the roseate spoonbill")
                let end = try paint()
                let name = try XCTUnwrap(end.nodes.first { $0.id == "chapter.title" })
                XCTAssertGreaterThan(name.visibleRect.height, 19)
                XCTAssertEqual(name.visibleRect.height, name.rect.height)
                let request = try XCTUnwrap(end.nodes.first { $0.id == "prompt" })
                XCTAssertGreaterThan(request.rect.height, size.height)
                XCTAssertEqual(request.visibleRect.maxY, request.rect.maxY)
                XCTAssertEqual(view.slots["prompt"]?.layout?.height, request.rect.height)
                try SnapshotRenderer.writePNG(root, to: output.appendingPathComponent("reply-brief.png"), size: size)
                _ = engine.input(.scroll(point, -10_000))
                let beginning = try paint()
                let first = try XCTUnwrap(beginning.nodes.first { $0.id == "prompt" })
                XCTAssertEqual(first.visibleRect.minY, first.rect.minY)
                XCTAssertEqual(first.text, brief)
                XCTAssertFalse(beginning.nodes.contains { $0.id == "response" })
                try SnapshotRenderer.writePNG(root, to: output.appendingPathComponent("reply-opening.png"), size: size)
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
            // An original that still paints below a withdrawn summary must
            // not satisfy the summary’s own lettering check by prefix.
            let full = VaporScene.Node(id: "response.original.text", rect: CGRect(x: 12, y: 38, width: 262, height: 25),
                                       clip: box, style: .body, text: "The cover clears the trim.", role: .text)
            let expanded = folder.appendingPathComponent("scene-original.png")
            view.apply(try XCTUnwrap(builder.publish([base, reply, full], size: box.size)))
            try SnapshotRenderer.writePNG(root, to: expanded, size: size)
            view.apply(try XCTUnwrap(builder.publish([base, full], size: box.size)))
            XCTAssertThrowsError(try SnapshotRenderer.writePNG(root, to: expanded, size: size)) { error in
                XCTAssertTrue(error.localizedDescription.contains("for response"))
            }
            view.apply(try XCTUnwrap(builder.publish([base, reply], size: box.size)))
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
