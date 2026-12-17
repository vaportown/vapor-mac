// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import AppKit
import SwiftUI
import XCTest
@testable import VaporApp
@testable import VaporMacCore
@testable import VaporUI

@MainActor
final class NativeAppsScrollTests: XCTestCase {
    private func hidden(_ root: some View) -> NSWindow {
        VaporFonts.register()
        let host = NSHostingView(rootView: root.environment(\.accessibilityEnabled, true))
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 360, height: 480),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: SnapshotRenderer.snapshotAppearance)
        window.contentView = host
        XCTAssertFalse(window.isVisible)
        return window
    }

    private func viewport(_ view: NSView) -> VaporOverlayScrollView? {
        if let scroll = view as? VaporOverlayScrollView { return scroll }
        return view.subviews.lazy.compactMap { self.viewport($0) }.first
    }

    private func wait(_ host: NSView, line: UInt = #line, until ready: (NSScrollView) -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        repeat {
            host.layoutSubtreeIfNeeded()
            if let scroll = viewport(host), ready(scroll) { return }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        XCTFail("Expected the Apps viewport to settle. Clip \(String(describing: viewport(host)?.contentView.bounds))", line: line)
    }

    private func end(_ scroll: NSScrollView) throws {
        let height = try XCTUnwrap(scroll.documentView).bounds.height
        let clip = scroll.contentView
        clip.scroll(to: NSPoint(x: 0, y: height - clip.bounds.height))
        scroll.reflectScrolledClipView(clip)
    }

    private func button(_ id: String, in host: NSView) throws -> AnyObject {
        try SnapshotRenderer.element(in: host, id: "vapor.apps." + id, inScroll: id.hasPrefix("item.book-"), enabled: true)
    }

    private func scrollToLastBook(in host: NSView, first: Int = 1, last: Int = 68) async throws -> CGFloat {
        _ = try button("item.book-\(first)", in: host)
        try await wait(host) { ($0.documentView?.bounds.height ?? 0) > 2000 }
        let scroll = try XCTUnwrap(viewport(host))
        let firstHeight = try XCTUnwrap(scroll.documentView).bounds.height
        try end(scroll)
        try await wait(host) { ($0.documentView?.bounds.height ?? 0) > firstHeight + 200 }
        try end(scroll)
        _ = try button("item.book-\(last)", in: host)
        return scroll.contentView.bounds.minY
    }

    private func capture(_ name: String, in host: NSView) throws {
        guard let folder = ProcessInfo.processInfo.environment["VLINT_WALK_DIR"] else { return }
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        let url = URL(fileURLWithPath: folder).appendingPathComponent("apps-\(name).png")
        try SnapshotRenderer.writePNG(host, to: url, size: host.bounds.size)
    }

    // spec[verify app.native.local+3] spec[verify ui.navigation.compact-detail]
    func testReturningFromALaterAppItemRestoresTheShelf() async throws {
        let model = NativeAppsModel(client: AppsShelfJourney())
        let window = hidden(NativeAppsPage(model: model))
        defer { window.close() }
        let host = try XCTUnwrap(window.contentView)
        try await wait(host) { _ in model.snapshot != nil && !model.busy }
        XCTAssertTrue(try button("row", in: host).accessibilityPerformPress?() == true)
        let position = try await scrollToLastBook(in: host)
        try capture("list-later", in: host)
        XCTAssertTrue(try button("item.book-68", in: host).accessibilityPerformPress?() == true)
        _ = try button("item.save", in: host)
        XCTAssertEqual(model.values.title, "Inside a tide pool")
        try await wait(host) { $0.contentView.bounds.minY == 0 && ($0.documentView?.bounds.height ?? 0) > 0 }
        try capture("item-top", in: host)
        XCTAssertTrue(try button("back", in: host).accessibilityPerformPress?() == true)
        try await wait(host) { abs($0.contentView.bounds.minY - position) <= 1 }
        _ = try button("item.book-68", in: host)
        XCTAssertEqual(try XCTUnwrap(viewport(host)).contentView.bounds.minY, position, accuracy: 1)
        try capture("list-restored", in: host)
    }

    // spec[verify app.native.local+3]
    func testReloadWhileEditingFindsTheBookBeyondThePreviousPage() async throws {
        let client = AppsShelfJourney()
        let model = NativeAppsModel(client: client)
        await model.load()
        model.show("reading")
        let window = hidden(NativeAppsPage(model: model))
        defer { window.close() }
        let host = try XCTUnwrap(window.contentView)
        let position = try await scrollToLastBook(in: host)
        let book = try button("item.book-68", in: host)
        let before = try XCTUnwrap(book.accessibilityFrame?())
        XCTAssertTrue(book.accessibilityPerformPress?() == true)
        let save = try button("item.save", in: host)
        await client.prepend(60)
        // The fixture rejects writes. Reopen the same draft after the failed
        // save, with another window's additions now ahead of this book.
        XCTAssertTrue(save.accessibilityPerformPress?() == true)
        try await wait(host) { _ in model.error != nil && !model.busy }
        let reload = try SnapshotRenderer.element(in: host, text: "Reload apps", enabled: true)
        XCTAssertTrue(reload.accessibilityPerformPress?() == true)
        try await wait(host) { _ in model.app?.items.count == 128 && !model.busy }
        XCTAssertNil(model.error)
        XCTAssertNil(model.conflict)
        XCTAssertEqual(model.editingID, "book-68")
        XCTAssertTrue(try button("back", in: host).accessibilityPerformPress?() == true)
        try await wait(host) { $0.contentView.bounds.minY > position + 2000 }
        let after = try XCTUnwrap(try button("item.book-68", in: host).accessibilityFrame?())
        XCTAssertEqual(after.midY, before.midY, accuracy: 1)
        XCTAssertGreaterThan(try XCTUnwrap(viewport(host)).contentView.bounds.minY, position + 2000)
    }

    // spec[verify app.native.local+3]
    func testSearchAndNewAccountEachStartAtTheFirstPage() async throws {
        final class Visit: ObservableObject {
            @Published var id = UUID()
        }
        struct Shelf: View {
            @ObservedObject var visit: Visit
            let model: NativeAppsModel
            var body: some View {
                NativeAppsPage(model: model, account: SpacesAccount(visit: visit.id, credential: { nil }))
            }
        }
        let visit = Visit()
        let model = NativeAppsModel(client: AppsShelfJourney())
        await model.load()
        model.show("reading")
        let window = hidden(Shelf(visit: visit, model: model))
        defer { window.close() }
        let host = try XCTUnwrap(window.contentView)
        try await wait(host) { ($0.documentView?.bounds.height ?? 0) > 2000 }
        let firstPage = try XCTUnwrap(viewport(host)?.documentView).bounds.height
        _ = try await scrollToLastBook(in: host)
        model.search = "Field guide"
        // The clip can move before the new query's first page is measured.
        try await wait(host) {
            $0.contentView.bounds.minY == 0 && abs(($0.documentView?.bounds.height ?? 0) - firstPage) < 1
        }
        _ = try button("item.book-2", in: host)
        _ = try await scrollToLastBook(in: host, first: 2, last: 67)
        visit.id = UUID()
        try await wait(host) {
            $0.contentView.bounds.minY == 0 && abs(($0.documentView?.bounds.height ?? 0) - firstPage) < 1
        }
        _ = try button("item.book-2", in: host)
    }

    // spec[verify app.panel.custom]
    func testSearchingAPinnedAppStartsAtItsFirstMatch() async throws {
        let window = hidden(PinnedNativeApp(target: "reading", client: AppsShelfJourney()))
        defer { window.close() }
        let host = try XCTUnwrap(window.contentView)
        try await wait(host) { ($0.documentView?.bounds.height ?? 0) > 700 }
        let scroll = try XCTUnwrap(viewport(host))
        let firstHeight = try XCTUnwrap(scroll.documentView).bounds.height
        try end(scroll)
        try await wait(host) { ($0.documentView?.bounds.height ?? 0) > firstHeight + 300 }
        try end(scroll)
        let field = try XCTUnwrap(SnapshotRenderer.visibleTextField(in: host, placeholder: "Search this app"))
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText("Field guide", replacementRange: editor.selectedRange())
        try await wait(host) { $0.contentView.bounds.minY == 0 && ($0.documentView?.bounds.height ?? 0) > 700 }
        _ = try SnapshotRenderer.element(in: host, text: "Field guide 2", inScroll: true)
        XCTAssertTrue(field.currentEditor() === editor, "Searching should keep the insertion point.")
    }

    // spec[verify app.native.local+3]
    func testLibraryPlaceSurvivesChangingAppsWithIdenticalItemIDs() async throws {
        struct Library: NativeAppsServing {
            let shelf = AppsShelfJourney()
            func perform(_ command: NativeAppsCommand, revision: UInt64?) async throws -> NativeAppsSnapshot {
                let snapshot = try await shelf.perform(command, revision: revision)
                guard let original = snapshot.apps.first else { throw NativeAppsError("Missing reading list.") }
                let apps = (1...20).map { number in
                    var design = original.view
                    design.name = "Reading list \(number)"
                    return NativeApp(id: "list-\(number)", view: design, base: nil, mine: true,
                                     items: original.items, history: [])
                }
                return NativeAppsSnapshot(revision: 1, apps: apps, focus: nil, review: nil, file: nil)
            }
            func preview(_ url: URL, revision: UInt64) async throws -> (NativeAppsSnapshot, String) {
                throw NativeAppsError("Unexpected file preview.")
            }
        }
        let model = NativeAppsModel(client: Library())
        let window = hidden(NativeAppsPage(model: model))
        defer { window.close() }
        let host = try XCTUnwrap(window.contentView)
        try await wait(host) { ($0.documentView?.bounds.height ?? 0) > 850 && !model.busy }
        let library = try XCTUnwrap(viewport(host))
        try end(library)
        let position = library.contentView.bounds.minY
        XCTAssertGreaterThan(position, 300)
        XCTAssertTrue(try button("row", in: host).accessibilityPerformPress?() == true)
        XCTAssertNotEqual(model.activeID, "list-1")
        _ = try await scrollToLastBook(in: host)
        model.show("list-1")
        try await wait(host) { $0.contentView.bounds.minY == 0 }
        _ = try button("item.book-1", in: host)
        XCTAssertTrue(try button("back", in: host).accessibilityPerformPress?() == true)
        try await wait(host) { abs($0.contentView.bounds.minY - position) < 1 }
        _ = try button("row", in: host)
    }
}
#endif
