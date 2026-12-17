// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import CryptoKit
import Foundation
import XCTest

/// Only the model replay calls this. The ordinary and imported windows never
/// export a title or attach executable code to their reports.
struct SessionWindowLookups {
    struct Cell: Encodable {
        let id: String
        let title: String
        let rect: CGRect

        // The page needs the fictional title and bounds. Identity is only for
        // joining layouts here. Never serialize it or a whole session record.
        func encode(to encoder: Encoder) throws {
            var values = encoder.unkeyedContainer()
            try values.encode(title)
            for n in [rect.minX, rect.minY, rect.width, rect.height] { try values.encode(n) }
        }
    }

    struct Panel: Encodable {
        var layouts: [String: [Cell]] = [:]
        var titles: [String] = []
        var top: CGFloat = 0
        var height: CGFloat = 0

        /// Require the same session and title in all three views, and avoid
        /// targets that cannot be distinguished when their last words wrap.
        func candidates() -> [String] {
            let orders = ["model", "project", "latest"]
            return (layouts["model"] ?? []).compactMap { cell in
                guard (13...39).contains(cell.title.count) else { return nil }
                let prefix = cell.title.lowercased().prefix(24)
                for name in orders {
                    guard let rows = layouts[name] else { return nil }
                    let matches = rows.filter { $0.title.lowercased().prefix(24) == prefix }
                    guard matches.count == 1, matches[0].id == cell.id, matches[0].title == cell.title else { return nil }
                }
                return cell.title
            }.sorted { $0.count == $1.count ? $0 < $1 : $0.count < $1.count }
        }
    }

    private var library: [Int: [Int: Panel]] = [:]

    mutating func add(_ cells: [Cell], count: Int, width: Int, order: String) throws {
        let bounds = CGRect(x: 0, y: 0, width: width, height: 780)
        guard !cells.isEmpty, cells.count <= count, Set(cells.map(\.id)).count == cells.count,
              library[width]?[count]?.layouts[order] == nil else { throw CocoaError(.fileReadCorruptFile) }
        for (index, cell) in cells.enumerated() {
            guard !cell.rect.isEmpty, bounds.contains(cell.rect),
                  !cells.prefix(index).contains(where: { $0.rect.intersects(cell.rect) }) else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        library[width, default: [:]][count, default: Panel()].layouts[order] = cells.sorted {
            $0.rect.minY == $1.rect.minY ? $0.rect.minX < $1.rect.minX : $0.rect.minY < $1.rect.minY
        }
    }

    /// Three distinct targets per set, with no repeated titles across sets.
    /// Reassign an earlier choice when a narrower set has fewer options.
    static func assign(_ choices: [[String]]) throws -> [[String]] {
        var owner: [String: Int] = [:]
        func choose(_ index: Int, seen: inout Set<String>) -> Bool {
            for title in choices[index] where seen.insert(title).inserted {
                if let other = owner[title], !choose(other, seen: &seen) { continue }
                owner[title] = index
                return true
            }
            return false
        }
        for index in choices.indices {
            for _ in 0..<3 {
                var seen = Set<String>()
                guard choose(index, seen: &seen) else { throw CocoaError(.fileReadCorruptFile) }
            }
        }
        return choices.indices.map { index in owner.filter { $0.value == index }.keys.sorted() }
    }

    func write(to file: URL) throws {
        var output = library
        let sizes = [12, 75, 158]
        for width in [390, 1180] {
            let panels = try sizes.map { try XCTUnwrap(library[width]?[$0]) }
            let prompts = try Self.assign(panels.map { $0.candidates() })
            for (i, count) in sizes.enumerated() {
                var panel = panels[i]
                let frames = panel.layouts.values.joined().map(\.rect)
                panel.titles = prompts[i]
                panel.top = max(0, (try XCTUnwrap(frames.map(\.minY).min())).rounded(.down) - 5)
                panel.height = min(780, (try XCTUnwrap(frames.map(\.maxY).max())).rounded(.up) + 5) - panel.top
                output[width]?[count] = panel
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("scripts/session-window-lookup.html")
        let page = try String(contentsOf: url, encoding: .utf8)
        // The script is fixed. Titles only travel as encoded JSON and are
        // displayed with textContent. No renderer input is copied into script.
        let start = try XCTUnwrap(page.range(of: "<script>")).upperBound
        let end = try XCTUnwrap(page[start...].range(of: "</script>")).lowerBound
        let script = page[start..<end]
        let digest = Data(SHA256.hash(data: Data(script.utf8))).base64EncodedString()
        let result = page.replacingOccurrences(of: "SCRIPT_HASH", with: digest)
            .replacingOccurrences(of: "WINDOW_DATA", with: try encoder.encode(output).base64EncodedString())
        try result.write(to: file, atomically: true, encoding: .utf8)
    }
}

final class SessionWindowLookupTests: XCTestCase {
    typealias Cell = SessionWindowLookups.Cell
    private let first = CGRect(x: 12, y: 211, width: 108, height: 82)

    func testAChoiceMustIdentifyOneSessionInEveryOrder() {
        let common = Cell(id: "1", title: "Restore the album covers", rect: first)
        let moved = Cell(id: "2", title: common.title, rect: first)
        let similar = Cell(id: "3", title: common.title + " before reboot", rect: first)
        var sample = SessionWindowLookups.Panel(layouts: ["model": [common], "latest": [common]])
        XCTAssertTrue(sample.candidates().isEmpty)
        sample.layouts["project"] = [common]
        XCTAssertEqual(sample.candidates(), [common.title])
        sample.layouts["latest"] = [moved]
        XCTAssertTrue(sample.candidates().isEmpty)
        sample.layouts["latest"] = [common, similar]
        XCTAssertTrue(sample.candidates().isEmpty)
    }

    func testNineDistinctTargetsEvenWhenTheNextWindowHasFewerChoices() throws {
        let choices = [["a", "b", "c", "d", "e", "f"], ["a", "b", "c"], ["d", "g", "h", "i"]]
        XCTAssertEqual(try SessionWindowLookups.assign(choices), [["d", "e", "f"], ["a", "b", "c"], ["g", "h", "i"]])
        XCTAssertThrowsError(try SessionWindowLookups.assign([choices[1], choices[1]]))
    }

    func testRejectAmbiguousOrClippedTargetsAndOmitIdentities() throws {
        var samples = SessionWindowLookups()
        let cell = Cell(id: "private-key", title: "Restore map pins", rect: first)
        let overlap = Cell(id: "2", title: "Share selected notes", rect: first.offsetBy(dx: 72, dy: 0))
        let clipped = Cell(id: "3", title: "Share selected notes", rect: first.offsetBy(dx: -20, dy: 0))
        for rows in [[cell, overlap], [cell, cell], [clipped]] {
            XCTAssertThrowsError(try samples.add(rows, count: 12, width: 390, order: "model"))
        }
        let json = try JSONEncoder().encode(cell)
        XCTAssertEqual(String(decoding: json, as: UTF8.self), #"["Restore map pins",12,211,108,82]"#)
    }
}
#endif
