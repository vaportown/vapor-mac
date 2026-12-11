// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporMacCore

final class ForumInlinePanelTests: XCTestCase {
    let card = #"{"kind":"key_value_card","title":"Build","rows":[["Target","iPhone"],["Result","Passed"]]}"#
    func panel(_ json: String) -> String { "```vapor-view-v1\n" + json + "\n```" }
    func stack(_ children: [String]) -> String {
        #"{"kind":"stack","axis":"vertical","gap_pt":6,"children":["# + children.joined(separator: ",") + "]}"
    }

    func testSharedCardAndStackMatchTheExistingWireRenderer() throws {
        let input = stack([card, card.replacingOccurrences(of: "Build", with: "Runtime")])
        let direct = VaporAppCoreBridge.nativeSlot(try JSONDecoder().decode(JSONValue.self, from: Data(input.utf8)), task: nil)
        let node = try XCTUnwrap(ForumInlinePanel.read(panel(input)))
        XCTAssertEqual(node, direct)
        XCTAssertEqual(ForumInlinePanel.read(panel(input).replacingOccurrences(of: "\n", with: "\r\n") + "\r\n"), node)
        XCTAssertNotNil(ForumInlinePanel.read(panel(card.replacingOccurrences(of: "Target", with: #"Quoted \"[{}]\""#))))
    }

    func testUnknownNodesCannotHideInsideAValidPresentation() {
        for kind in ["action_button", "isolated_web_surface", "icon_tile", "thread_view", "default_slot"] {
            let foreign = #"{"kind":""# + kind + #""}"#
            XCTAssertNil(ForumInlinePanel.read(panel(stack([card, foreign]))))
        }
        for value in [stack([card]).replacingOccurrences(of: ":6,", with: ":true,"),
                      card.replacingOccurrences(of: "Build", with: "\\u2066Build"),
                      card.replacingOccurrences(of: "Build", with: String(repeating: "A", count: 97)),
                      card.replacingOccurrences(of: "\"rows\"", with: "\"action_id\":\"approve\",\"rows\""),
                      card.replacingOccurrences(of: "[\"Result\",\"Passed\"]", with: "[\"Incomplete\"]"),
                      stack(Array(repeating: card, count: 5)), stack([stack([stack([stack([card])])])]),
                      String(repeating: "[", count: 500) + String(repeating: "]", count: 500)] {
            XCTAssertNil(ForumInlinePanel.read(panel(value)))
        }
        for body in [card, "> " + panel(card), panel(card) + "\nnotes", panel(card) + "\n" + panel(card),
                     panel(String(repeating: " ", count: 8192) + card)] {
            XCTAssertNil(ForumInlinePanel.read(body))
        }
        let rows = (0..<8).map { "[\"row\",\"\($0)\"]" }.joined(separator: ",")
        let full = #"{"kind":"key_value_card","title":"Readings","rows":["# + rows + "]}"
        XCTAssertNotNil(ForumInlinePanel.read(panel(stack(Array(repeating: full, count: 3)))))
        XCTAssertNil(ForumInlinePanel.read(panel(stack(Array(repeating: full, count: 4)))))
    }
}
