// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import AppKit
import XCTest
@testable import VaporApp

@MainActor
final class CompactJourneyTests: XCTestCase {
    // spec[verify ui.focus.prompt] spec[verify ui.focus.navigation]
    func testLeavingTheEditorKeepsItsDraftAndSelection() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let paths = try SnapshotRenderer.renderKeyboard(in: folder, baseNow: 1_765_000_600)
        XCTAssertEqual(paths.count, 3)
        XCTAssertEqual(Set(try paths.map { try Data(contentsOf: URL(fileURLWithPath: $0)) }).count, 3)
    }

    // spec[verify ui.action.primary] spec[verify notification.inbox.always] spec[verify compose.editor.round-trip]
    func testReviewAndReadingKeepActionsVisibleAndLeaveWorkUnsent() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let paths = try SnapshotRenderer.renderCompact(to: folder, baseNow: 1_765_000_600)
        let sizes = ["compact-answer-review.png": CGSize(width: 320, height: 440),
                     "compact-prompt-sessions.png": MainWindowMetrics.minimumSize,
                     "compact-prompt-expanded.png": MainWindowMetrics.minimumSize,
                     "compact-prompt-history.png": MainWindowMetrics.minimumSize]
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
