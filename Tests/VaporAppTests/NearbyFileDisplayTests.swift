// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CryptoKit
import Foundation
import VaporMacCore
@testable import VaporTabLink
import VaporUI
import XCTest

final class NearbyFileDisplayTests: XCTestCase, @unchecked Sendable {
    #if DEBUG
    // spec[verify files.preview.from-paired-host] spec[verify files.preview.directory] spec[verify session.live.revocation]
    @MainActor func testFolderWithdrawalKeepsSummariesAndDisconnectClearsTheNextPreview() async throws {
        let publisher = NearbyFilePreview.Publisher()
        let phone = NearbyFilePreview.Reader()
        let links = NearbyReading.Reader()
        let subject = FieldSubject(kind: .session, id: "fixture", host: "studio", project: "build")
        let visit = UUID()
        let binding = random32()
        let pixel = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        let page = Data(#"{"chapters":[{"first":1,"last":1,"summary":"Build"}],"latest":"Ready","pending":false}"#.utf8)
        let host = try NearbyHistoryHost(binding: binding, loopback: true) { request in
            if let request {
                guard NearbyFilePreview.Offer.matches(request) else { throw CancellationError() }
                return await publisher.frame(request, visit: visit)
            }
            var summary = try SharedChapterHistory.read(page, expand: nil)
            summary.folder = await publisher.confirmedFolder(visit: visit)
            return try summary.encode()
        }
        host.onClose = { publisher.detach(visit) }
        defer { host.close() }
        let until = ContinuousClock.now + .seconds(4)
        while host.port == nil && ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(10)) }
        let viewer = try NearbyHistoryViewer(binding: binding, code: XCTUnwrap(host.code), loopback: XCTUnwrap(host.port))
        viewer.onClose = { phone.update(nil) }
        let timeout = Task {
            try await Task.sleep(for: .seconds(12))
            viewer.close()
            XCTFail("The folder reader did not finish.")
        }
        defer { timeout.cancel(); viewer.close() }

        func refresh() async throws {
            let bytes = try await viewer.update(expand: nil)
            let summary = try SharedChapterHistory.read(bytes, expand: nil)
            XCTAssertEqual(summary.latest, "Ready")
            XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("Drafts"))
            phone.update(summary.preview, folder: summary.folder)
        }
        func read() async throws -> Int {
            let pending = try XCTUnwrap(phone.pending)
            let bytes = try await viewer.update(expand: pending.index)
            try phone.receive(bytes, for: pending)
            return pending.index
        }
        func openPreview() async throws -> Int {
            try await refresh()
            XCTAssertNil(phone.pending)
            let tab = try XCTUnwrap(PhonePanelOffer(links: links, files: phone, subject: subject, current: { true }))
            XCTAssertTrue(tab.open(in: subject))
            _ = try await read()
            for name in ["Drafts", "Review.txt"] {
                let row = try XCTUnwrap(phone.page?.items.first { $0.name == name })
                phone.choose(row.id)
                if row.file == nil { _ = try await read() }
            }
            _ = try await read()
            guard case .text(let text) = await NearbyFileDisplay.load(phone, for: tab) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            XCTAssertEqual(text, "Ready for the second review.")
            let page = try XCTUnwrap(phone.page)
            phone.backToFolder()
            XCTAssertEqual(phone.page, page)
            XCTAssertNil(phone.content)
            let png = try XCTUnwrap(page.items.first { $0.name == "Review.png" })
            phone.choose(png.id)
            let pending = try XCTUnwrap(phone.pending)
            let held = try await viewer.update(expand: pending.index)
            phone.backToFolder()
            phone.choose(png.id)
            try phone.receive(held, for: pending)
            XCTAssertNil(phone.content)
            let index = try await read()
            guard case .image(let image) = await NearbyFileDisplay.load(phone, for: tab) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            XCTAssertEqual(image.width, 1)
            XCTAssertEqual(phone.content, pixel)
            return index
        }

        let first = try await NearbyFolder.example(publisher, visit: visit, subject: subject, image: pixel)
        let retired = try await openPreview()
        publisher.withdraw(first)
        try await refresh()
        XCTAssertFalse(phone.available || phone.expanded)
        XCTAssertNil(phone.content)
        _ = try await NearbyFolder.example(publisher, visit: visit, subject: subject, image: pixel)
        let stale = try await viewer.update(expand: retired)
        XCTAssertTrue(stale.isEmpty)
        let next = try await openPreview()
        XCTAssertNotEqual(next, retired)
        host.close()
        let deadline = ContinuousClock.now + .seconds(3)
        while phone.available && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(publisher.sharing || phone.available || phone.expanded)
        XCTAssertNil(phone.page)
        XCTAssertNil(phone.content)
    }
    #endif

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
            return try XCTUnwrap(PhonePanelOffer(links: links, files: files, subject: subject, current: { true }))
        }
        func read(_ selection: PhonePanelOffer) async throws -> NearbyFileDisplay? {
            XCTAssertTrue(selection.open(in: subject))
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
            XCTAssertFalse(broken.open(in: subject))
            XCTAssertNil(files.request)
            guard case .image(let image) = try await read(replacement) else { return XCTFail("The new PNG did not open.") }
            XCTAssertEqual(image.width, 1)
            XCTAssertEqual(image.height, 1)
            let retired = await NearbyFileDisplay.load(files, for: broken)
            XCTAssertNil(retired)
            files.update(nil)
            let withdrawn = await NearbyFileDisplay.load(files, for: replacement)
            XCTAssertNil(withdrawn)
            XCTAssertFalse(replacement.open(in: subject))
        }
        let binary = try await share(Data([65, 0, 66]), mime: "text/plain")
        guard case .unavailable = try await read(binary) else { return XCTFail("Binary content reached the text view.") }
        let text = try await share(Data("Read **this** literally".utf8), mime: "text/markdown")
        guard case .text(let value) = try await read(text) else { return XCTFail("The reviewed text did not open.") }
        XCTAssertEqual(value, "Read **this** literally")
    }
}
