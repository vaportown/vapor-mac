// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporUI
import VaporMacCore

final class MarkdownImageTests: XCTestCase {
    private let line = #"{"file":"f_g2qcmbzc248wrna0vt0x58xjnn","sha256":"cc4a48b076ba0975fefccf6f824c712201767eb6051fa38a7bf4f0b794ac0b93","mime":"image/png","bytes":69,"alt":"A red square"}"#
    private var fenced: String { "```vapor-image\n" + line + "\n```" }

    // spec[verify forum.page.rich]
    func testOnlyCompleteTopLevelHostImageFencesDescribeSavedFiles() throws {
        for text in [fenced, fenced + "\n", "Café 🐚\n\n" + fenced + "\n\nTwo.", fenced + "\nMore"] {
            let entries = MarkdownReading.project(text)
            let images = entries.compactMap(\.image)
            XCTAssertEqual(images.count, 1, text)
            let image = try XCTUnwrap(images.first)
            XCTAssertEqual(image.alt, "A red square")
            XCTAssertEqual(image.file, "f_g2qcmbzc248wrna0vt0x58xjnn")
            XCTAssertEqual(image.bytes, 69)
            XCTAssertEqual(image.mime, "image/png")
            let entry = try XCTUnwrap(entries.first { $0.image != nil })
            XCTAssertEqual(entry.block.runs.map(\.text).joined().trimmingCharacters(in: .newlines), line)
        }
        for text in [String(fenced.dropLast()), fenced + " trailing", fenced + " ", " " + fenced,
                     "\t" + fenced, fenced.replacingOccurrences(of: "\n", with: "\r\n"),
                     fenced.replacingOccurrences(of: "vapor-image", with: "vapor-image "),
                     fenced.replacingOccurrences(of: "```", with: "~~~"),
                     "> " + fenced.replacingOccurrences(of: "\n", with: "\n> "),
                     "* " + fenced.replacingOccurrences(of: "\n", with: "\n  "),
                     "````swift\n" + fenced + "\n````",
                     "```json\n" + line + "\n```", fenced + "`"] {
            let entries = MarkdownReading.project(text)
            XCTAssertFalse(entries.isEmpty)
            XCTAssertTrue(entries.allSatisfy { $0.image == nil }, text)
        }
    }

    func testMalformedOrAmbiguousDescriptionsStayInTheSource() {
        XCTAssertNotNil(ForumImage.read(line))
        for (part, replacement) in [
            ("f_g2", "../"), ("f_g2", "f_I2"), ("f_g2", "f_2"), ("f_g2", "f_%2"),
            ("cc4a", "CC4A"), ("cc4a", "ff"), ("cc4a", "gg4a"), ("image/png", "image/svg+xml"),
            (":69", ":0"), (":69", ":069"), (":69", ":1e0"), (":69", ":69.0"), (":69", ":4194305"),
            (":69", ":-5"), (":69", ":true"), (":69", #":"69""#),
            ("{", #"{"url":"https://example.invalid","#), ("{", #"{"\u0066ile":"unrelated","#),
            ("{", #"{"alt":"second","#), ("{", "{\n"), ("{", "{" + String(repeating: " ", count: 2_048)),
            ("A red square", ""), ("A red square", "  "), ("A red square", "Space "),
            ("A red square", #"Left\u202eright"#), ("A red square", #"Line\nbreak"#),
            ("A red square", #"A\u2028B"#), ("A red square", String(repeating: "é", count: 129))
        ] {
            let invalid = line.replacingOccurrences(of: part, with: replacement)
            XCTAssertNil(ForumImage.read(invalid), replacement)
        }
        XCTAssertNotNil(ForumImage.read(line.replacingOccurrences(of: ":69", with: ":4194304")))
        XCTAssertNotNil(ForumImage.read(line.replacingOccurrences(of: "A red square", with: String(repeating: "é", count: 128))))
    }

    // spec[verify markdown.remote.no-fetch] spec[verify forum.page.diagrams]
    @MainActor func testPreviewShowsCaptionsWithoutControlsLinksOrFileIdentifiers() async throws {
        let sketch = #"{"layout":"sketch","id":"camp","width":540,"height":160,"ariaLabel":"Take the path.","items":[{"kind":"box","x":40,"y":30,"width":155,"height":78,"text":"Camp"}]}"#
        let body = "Quiet **cove**\n\n```vapor-sketch\n" + sketch + "\n```\n\n" + fenced
        let input = MarkdownPreview.Input(body)
        XCTAssertFalse(input.fallback.contains("file"))
        XCTAssertNil(MarkdownPreview.Inline().read(input))
        let result = await MarkdownPreview.shared.render(input)
        let spans = try XCTUnwrap(result?.spans)
        XCTAssertTrue(spans.allSatisfy { $0.link == nil })
        XCTAssertEqual(spans.map(\.run.text).joined(), "Quiet cove · Take the path. · A red square")
        let alt = fenced.replacingOccurrences(of: "A red square", with: "https://example.invalid/photo")
        let url = await MarkdownPreview.shared.render(.init(alt))
        XCTAssertEqual(url?.spans.count, 1)
        XCTAssertNil(url?.spans.first?.link)
    }

    @MainActor func testTruncatedMediaDoesNotLeakWireTextOrRequireASecondParse() async throws {
        for (name, label) in [("vapor-image", "Image"), ("vapor-sketch", "Diagram")] {
            let body = "```" + name + "\r\n{" + String(repeating: " ", count: 1_100) + "}\r\n```"
            let input = MarkdownPreview.Input(body)
            XCTAssertTrue(input.truncated)
            XCTAssertFalse(input.fallback.contains("{"))
            let result = await MarkdownPreview.shared.render(input)
            XCTAssertEqual(result?.spans.map(\.run.text).joined(), label + "…")
        }
    }

    @MainActor func testClippedAddressInAnImageDescriptionDoesNotExposeTheJSONTail() async throws {
        let address = "https://example.invalid/" + String(repeating: "z", count: 120)
        let intro = String(repeating: "a", count: 810) + "\n\n"
        let input = MarkdownPreview.Input(intro + fenced.replacingOccurrences(of: "A red square", with: address))
        XCTAssertTrue(input.parts.literal?.contains("f_g2") == true)
        let result = await MarkdownPreview.shared.render(input)
        let caption = try XCTUnwrap(result?.spans.map(\.run.text).joined())
        XCTAssertTrue(caption.hasSuffix("Image…"))
        XCTAssertFalse(caption.contains("f_g2"))
        XCTAssertFalse(caption.contains("https:"))
        let after = MarkdownPreview.Input(fenced + "\n\n" + address, end: .truncated)
        let ordinary = await MarkdownPreview.shared.render(after)
        let text = try XCTUnwrap(ordinary?.spans.map(\.run.text).joined())
        XCTAssertTrue(text.hasPrefix("A red square"))
        XCTAssertTrue(text.hasSuffix(address + "…"))
        XCTAssertTrue(ordinary?.spans.allSatisfy { $0.link == nil } == true)
    }
}
