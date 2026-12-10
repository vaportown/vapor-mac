// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporMacCore

final class EntityAvatarTests: XCTestCase {
    #if canImport(CryptoKit)
    func testSessionAndMissionShareThePublishedVectors() {
        let cases: [(EntityAvatar.Kind, [String])] = [
            (.session, ["10001", "01110", "10001", "01010", "01110"]),
            (.mission, ["00100", "01110", "01010", "01110", "00100"])
        ]
        for (kind, expected) in cases {
            let avatar = EntityAvatar(kind: kind, id: "example-42")
            XCTAssertEqual(avatar.accent, 0xDA9DE3)
            XCTAssertEqual(EntityAvatar.background, 0x18202B)
            for y in 0..<7 {
                let row = (0..<7).map { avatar.isLit(column: $0, row: y) ? "1" : "0" }.joined()
                XCTAssertEqual(row, (1...5).contains(y) ? "0" + expected[y - 1] + "0" : "0000000")
            }
        }
    }
    #endif

    func testRowAndHeaderUseTheSameIdentityAcrossRenamesAndOlderProjections() {
        func record(_ title: String) -> TaskRecord {
            var record = TaskRecord(id: "example-42", prompt: title, title: title, provider: .claude, cwd: "/tmp", project: "",
                       rexSession: "", state: .working, headline: "", createdAtSecs: 1, updatedAtSecs: 1)
            record.facets["session-art"] = .object(["icon_sha256": .string("old")])
            return record
        }
        let legacy = VaporViewNode.iconTile(sha256: "old", statusMark: .working, wrapsDefaultSlot: true)
        for visual in [VaporViewNode.defaultSlot, legacy] {
            XCTAssertEqual(visual.sessionVisual(.sessionRowLeadingVisual, record: record("Before")),
                           .sessionAvatar(id: "example-42", size: 18, status: .working))
            XCTAssertEqual(visual.sessionVisual(.sessionDetailHeaderVisual, record: record("After")),
                           .sessionAvatar(id: "example-42", size: 20, status: .working))
        }
        let plugin = VaporViewNode.iconTile(sha256: "own", wrapsDefaultSlot: true, fallbackGlyph: "♡", accentHex: "#123456")
        XCTAssertEqual(plugin.sessionVisual(.sessionRowLeadingVisual, record: record("After")), plugin)
        let extensionNode = VaporViewNode.stack(axis: .horizontal, children: [.defaultSlot, plugin])
        XCTAssertEqual(extensionNode.sessionVisual(.sessionRowLeadingVisual, record: record("After")),
                       .stack(axis: .horizontal, children: [.sessionAvatar(id: "example-42", size: 18, status: .working), plugin]))
        #if canImport(CryptoKit)
        var unpersisted = record("Before")
        unpersisted.facets = [:]
        for (glyph, tint) in [("\u{f029a}", "#e879d8"), ("\u{f048b}", "#DA9DE3")] {
            let builtin = VaporViewNode.iconTile(sha256: "", wrapsDefaultSlot: true, fallbackGlyph: glyph, accentHex: tint)
            XCTAssertEqual(builtin.sessionVisual(.sessionRowLeadingVisual, record: unpersisted),
                           .sessionAvatar(id: "example-42", size: 18, status: .working))
        }
        #endif
        XCTAssertEqual(legacy.sessionVisual(.sessionRowBadges, record: record("After")), legacy)
    }
}
