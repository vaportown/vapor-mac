// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporUI
import VaporMacCore

final class MarkdownSketchTests: XCTestCase {
    let drawing = #"""
    {"layout":"sketch","id":"status","width":540,"height":160,"ariaLabel":"A draft becomes a note.",
    "items":[{"kind":"box","x":40,"y":30,"width":155,"height":78,"copies":2,"text":"Draft"},
    {"kind":"arrow","points":[[208,69],[256,35],[280,35],[320,69]]},
    {"kind":"pill","x":340,"y":30,"width":170,"height":78,"color":"purple","text":"Note"}]}
    """#

    // spec[verify forum.page.diagrams]
    func testCompleteDrawingInsideProsePreservesTheSourceAndDescription() throws {
        let page = "Équipe → Notes\n\n```vapor-sketch\n" + drawing + "\n```\n\nKeep this note."
        let entries = MarkdownReading.project(page)
        XCTAssertEqual(entries.count, 3)
        let entry = try XCTUnwrap(entries.first { $0.sketch != nil })
        let sketch = try XCTUnwrap(entry.sketch)
        XCTAssertEqual(sketch.ariaLabel, "A draft becomes a note.")
        XCTAssertEqual(sketch.items.count, 3)
        XCTAssertEqual(sketch.items[1].points?.count, 4)
        XCTAssertEqual(entry.block.runs.map(\.text).joined().trimmingCharacters(in: .newlines), drawing)
    }

    func testIncompleteOrUnsupportedDrawingsRemainCode() {
        for body in ["```json\n" + drawing + "\n```", "```vapor-sketch\n" + drawing,
                     "```vapor-sketch\n" + drawing.replacingOccurrences(of: "pill", with: "script") + "\n```"] {
            let entries = MarkdownReading.project(body)
            XCTAssertFalse(entries.isEmpty)
            XCTAssertTrue(entries.allSatisfy { $0.sketch == nil })
        }
    }

    // spec[verify summary.media.render]
    @MainActor func testReplyDiagramUsesTheSameProfileAndLeavesOtherFormatsAsText() throws {
        let attachment = AttachmentDiagram(source: drawing)
        XCTAssertEqual(attachment.sketch?.ariaLabel, "A draft becomes a note.")
        XCTAssertEqual(attachment.source, drawing)
        for source in ["graph TD; A --> B", "<svg><text>Example</text></svg>",
                       drawing.replacingOccurrences(of: "pill", with: "unknown"), String(drawing.dropLast())] {
            let fallback = AttachmentDiagram(source: source)
            XCTAssertNil(fallback.sketch)
            XCTAssertEqual(fallback.source, source)
        }
    }

    func testFramesNeverStackAndLabelsUseOnlyTheAnchorPoint() throws {
        let frame = drawing.replacingOccurrences(of: #""kind":"box""#, with: #""kind":"frame""#)
            .replacingOccurrences(of: #","text":"Draft""#, with: "")
        XCTAssertNil(ForumSketch.read(frame))
        XCTAssertNotNil(ForumSketch.read(frame.replacingOccurrences(of: #""copies":2"#, with: #""copies":1"#)))
        let labeled = drawing.replacingOccurrences(of: #""kind":"box""#, with: #""kind":"label""#)
            .replacingOccurrences(of: #""width":155"#, with: #""width":1e290"#)
        let item = try XCTUnwrap(ForumSketch.read(labeled)?.items.first)
        XCTAssertEqual(item.drawnWidth, 0)
        XCTAssertEqual(item.drawnHeight, 0)
    }

    func testDrawingBudgetsAndPointArity() {
        for (old,new) in [("540","999999"), ("[208,69]","[208]"), ("[320,69]", "[-9000,3]"),
                          ("copies\":2", "copies\":1000"), ("Draft", "Bad\\u001b"), ("A draft becomes a note.", "")] {
            XCTAssertNil(ForumSketch.read(drawing.replacingOccurrences(of: old, with: new)))
        }
        XCTAssertNil(ForumSketch.read(String(repeating: " ", count: 32768) + drawing))
    }
}
