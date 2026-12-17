// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CryptoKit
import Foundation
import VaporMacCore
import VaporUI
import XCTest

final class NearbyFileDisplayTests: XCTestCase, @unchecked Sendable {
    // spec[verify files.preview.from-paired-host] spec[verify session.live.revocation]
    @MainActor func testUnreadablePNGRequiresAnotherTapForTheApprovedReplacement() async throws {
        let publisher = NearbyFilePreview.Publisher()
        let files = NearbyFilePreview.Reader()
        let links = NearbyReading.Reader()
        let subject = FieldSubject(kind: .session, id: "fixture", host: "studio", project: "build")
        let visit = UUID()
        func share(_ bytes: Data, mime: String = "image/png") async throws -> PhonePanelOffer {
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            let row = try XCTUnwrap(NearbyFilePreview.Selection(file: "f_" + String(repeating: "1", count: 26),
                mime: mime, bytes: bytes.count, sha256: digest))
            publisher.attach(visit, subject: subject) { _, index in index == nil ? Data() : bytes }
            files.update(try await publisher.approve(row, subject: subject, visit: visit))
            XCTAssertNil(files.request)
            XCTAssertNil(files.content)
            return try XCTUnwrap(PhonePanelOffer(links: links, files: files))
        }
        func read(_ selection: PhonePanelOffer) async throws -> NearbyFileDisplay? {
            XCTAssertTrue(selection.open())
            let request = try XCTUnwrap(files.request)
            try files.receive(await publisher.frame(request, visit: visit), for: request)
            return await NearbyFileDisplay.load(files, for: selection)
        }

        let pixel = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        for damaged in [Data(pixel.prefix(8)), Data("<svg></svg>".utf8)] {
            let broken = try await share(damaged)
            guard case .unavailable = try await read(broken) else { return XCTFail("A bad PNG must not render.") }
            files.collapse()
            XCTAssertNil(files.content)
            let replacement = try await share(pixel)
            XCTAssertFalse(broken.open())
            XCTAssertNil(files.request)
            guard case .image(let image) = try await read(replacement) else { return XCTFail("The new PNG did not open.") }
            XCTAssertEqual(image.width, 1)
            XCTAssertEqual(image.height, 1)
            let retired = await NearbyFileDisplay.load(files, for: broken)
            XCTAssertNil(retired)
            files.update(nil)
            let withdrawn = await NearbyFileDisplay.load(files, for: replacement)
            XCTAssertNil(withdrawn)
            XCTAssertFalse(replacement.open())
        }
        let binary = try await share(Data([65, 0, 66]), mime: "text/plain")
        guard case .unavailable = try await read(binary) else { return XCTFail("Binary content reached the text view.") }
        let text = try await share(Data("Read **this** literally".utf8), mime: "text/markdown")
        guard case .text(let value) = try await read(text) else { return XCTFail("The reviewed text did not open.") }
        XCTAssertEqual(value, "Read **this** literally")
    }
}
