// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import AppKit
import SwiftUI
import VaporMacCore
import XCTest
@testable import VaporApp
@testable import VaporUI

@MainActor
final class AppsJourneyTests: XCTestCase {
    // spec[verify ui.navigation.compact-detail]
    func testBackSwipeStartsOnTheLeadingEdgeAndLeavesVerticalScrollingAlone() {
        func accepts(_ x: CGFloat, _ dx: CGFloat, _ dy: CGFloat, _ direction: LayoutDirection = .leftToRight) -> Bool {
            VaporBackSwipe.matches(width: 320, startX: x, translation: CGSize(width: dx, height: dy), direction: direction)
        }
        XCTAssertTrue(accepts(24, 70, 12))
        XCTAssertTrue(accepts(296, -71, 25, .rightToLeft))
        XCTAssertFalse(accepts(25, 120, 1))
        XCTAssertFalse(accepts(2, 69, 0))
        XCTAssertFalse(accepts(2, 90, 48))
        XCTAssertFalse(accepts(2, 90, 3, .rightToLeft))
        XCTAssertFalse(accepts(316, 90, 8, .rightToLeft))
    }

    // spec[verify app.native.local+3]
    func testComparisonLetsThePersonResumeADraftWithoutSavingIt() async throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let client = NativeAppsClient(directory: folder.appendingPathComponent("apps"))
        let model = NativeAppsModel(client: client)
        await model.load()
        await model.apply(.create(name: "Books"))
        let id = try XCTUnwrap(model.activeID)
        // spec[verify app.panel.custom]
        let local = try XCTUnwrap(model.snapshot)
        let definition = try XCTUnwrap(model.app?.view.id)
        XCTAssertEqual(PinnedNativeApp.resolve(id, in: local)?.id, id)
        XCTAssertEqual(PinnedNativeApp.resolve(definition, in: local)?.id, id)
        XCTAssertNil(PinnedNativeApp.resolve("another-installation", in: local))
        model.editItem()
        model.values.title = "A book"
        await model.apply(.save(app: id, id: nil, values: model.values))
        let item = try XCTUnwrap(model.app?.items.first)
        model.editItem(item)
        model.values.title = "Draft book"
        var changed = item.values
        changed.title = "Saved book"
        _ = try await client.perform(.save(app: id, id: item.id, values: changed), revision: model.snapshot?.revision)
        await model.apply(.save(app: id, id: item.id, values: model.values))
        XCTAssertNotNil(model.error)
        await model.reload()
        let page = NativeAppsPage(model: model).environment(\.accessibilityEnabled, true)
        let url = folder.appendingPathComponent("review.png")
        try SnapshotRenderer.renderPNG(view: page, to: url, size: CGSize(width: 320, height: 540)) { host in
            _ = try SnapshotRenderer.element(in: host, text: "Draft book", inScroll: true)
            _ = try SnapshotRenderer.element(in: host, text: "Saved book", inScroll: true)
            let keep = try SnapshotRenderer.element(in: host, text: "Keep my draft", inScroll: true, enabled: true)
            XCTAssertEqual(keep.accessibilityPerformPress?(), true)
            _ = try SnapshotRenderer.element(in: host, id: "vapor.apps.item.save", enabled: true)
        }
        XCTAssertNil(model.conflict)
        XCTAssertEqual(model.values.title, "Draft book")
        XCTAssertEqual(model.item?.values.title, "Saved book")
    }

    // spec[verify app.native.local+3]
    func testANameAndTitleAreEnoughAtCompactWidth() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let journey = try AppsJourney()
        defer { try? journey.close() }
        let model = journey.model
        let url = temporarySnapshotURL()
        let page = NativeAppsPage(model: model).environment(\.accessibilityEnabled, true)
        try SnapshotRenderer.renderPNG(view: page, to: url, size: CGSize(width: 320, height: 420)) { host in
            // Wait for the real library operation before looking up the next
            // enabled control. Its accessibility deadline is separate.
            @MainActor func waitFor(_ destination: NativeAppsModel.Page, after action: String) throws {
                let deadline = ContinuousClock.now + .seconds(12)
                while true {
                    if let error = model.error { throw NativeAppsError("\(action) failed. \(error)") }
                    if !model.busy, model.snapshot != nil, model.page == destination { return }
                    guard ContinuousClock.now < deadline else {
                        throw NativeAppsError("Expected \(destination) after \(action). At \(model.page), busy \(model.busy).")
                    }
                    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                }
            }
            @MainActor func press(_ id: String, header: Bool = false) throws {
                let button = try SnapshotRenderer.element(in: host, id: "vapor.apps." + id,
                                                          inScroll: !header, enabled: true)
                guard button.accessibilityPerformPress?() == true else { throw NativeAppsError("Could not press " + id) }
            }
            try waitFor(.library, after: "opening Apps")
            XCTAssertEqual(model.snapshot?.apps.count, 0)
            try press("new")
            _ = try SnapshotRenderer.element(in: host, id: "vapor.apps.create", inScroll: true)
            model.name = "Books"
            try press("create")
            try waitFor(.app, after: "create")
            let created = try XCTUnwrap(model.app)
            XCTAssertEqual(model.snapshot?.apps.map(\.id), [created.id])
            XCTAssertTrue(created.mine)
            XCTAssertEqual(created.view.name, "Books")
            XCTAssertTrue(created.items.isEmpty)
            try press("add")
            _ = try SnapshotRenderer.element(in: host, id: "vapor.apps.item.save")
            model.values.title = "Read next"
            try press("item.save", header: true)
            try waitFor(.app, after: "item.save")
            let saved = try XCTUnwrap(model.app)
            XCTAssertEqual(saved.id, created.id)
            XCTAssertEqual(saved.items.map(\.values.title), ["Read next"])
            try press("edit")
            try press("layout.tag")
            try press("design.save", header: true)
            try waitFor(.app, after: "design.save")
            XCTAssertEqual(model.app?.id, created.id)
            try press("share", header: true)
            try waitFor(.review, after: "share")
            XCTAssertEqual(model.review?.app, created.id)
            _ = try SnapshotRenderer.element(in: host, id: "vapor.apps.confirm", text: "Share app", inScroll: true)
            XCTAssertEqual(model.app?.view.layout, .tag)
            XCTAssertEqual(model.app?.items.first?.values.title, "Read next")
            XCTAssertEqual(model.review?.kind, .share)
            XCTAssertNil(model.export)
        }
    }

    // spec[verify app.native.local+3] spec[verify app.share.definition]
    func testOpenEditAndReviewWithoutExporting() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let paths = try SnapshotRenderer.renderApps(to: folder, baseNow: 1_765_000_600)
        let sizes = ["apps-empty.png": MainWindowMetrics.minimumSize,
                     "apps-items.png": MainWindowMetrics.defaultSize,
                     "apps-design.png": MainWindowMetrics.compactPreviewSize,
                     "apps-share.png": MainWindowMetrics.compactPreviewSize]
        XCTAssertEqual(paths.count, sizes.count)
        XCTAssertEqual(Set(paths), Set(sizes.keys.map { folder.appendingPathComponent($0).path }))
        var images = Set<Data>()
        for (name, size) in sizes {
            let bytes = try Data(contentsOf: folder.appendingPathComponent(name))
            XCTAssertTrue(images.insert(bytes).inserted, "Repeated screen: " + name)
            let image = try XCTUnwrap(NSBitmapImageRep(data: bytes))
            XCTAssertEqual(image.pixelsWide, 2 * Int(size.width))
            XCTAssertEqual(image.pixelsHigh, 2 * Int(size.height))
        }
    }
}
#endif
