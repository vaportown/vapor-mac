// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CryptoKit
import Foundation
import CoreGraphics
@testable import VaporApp
@testable import VaporMacCore
@testable import VaporTabLink
import VaporUI
import XCTest

final class NearbyTurnImageTests: XCTestCase {
    @MainActor private final class Fixture {
        var visit = UUID()
        var owner = "synthetic-account"
        var exchange = "private-exchange"
        var replyExchange: String?
        var revision = String(repeating: "a", count: 64)
        var turn = 5
        var summary = "Verified the chart."
        var readCount = 0
        var interrupt: (() -> Void)?
        var pause = false
        var reading = false
        let kind: NearbyTurn.Kind
        var attachment = "image"
        var part: NearbyTurn.ImagePart?
        var text = "Private original."
        var transmitted: Data?
        var bytes: Data { kind == .png ? pixel : Data(text.utf8) }
        var pixel = Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!

        init(kind: NearbyTurn.Kind = .png) { self.kind = kind }

        func source() throws -> NearbyTurn.Source {
            var row = TaskRecord(id: "fixture-task", prompt: "Private prompt", title: "", provider: .claude,
                cwd: "", project: "", rexSession: "", sessionId: "fixture-wrapper", state: .working,
                headline: "", createdAtSecs: 1, updatedAtSecs: 3, hostId: "fixture-host")
            row.facets["vapor.native_session"] = .object([
                "provider": .string("claude"), "id": .string("11111111-1111-1111-1111-111111111111")
            ])
            let features = DaemonFeatures(version: nil, features: ["history-chapters-v1", "history-turn-original-v1"],
                                          host: "fixture-host")
            let request = try XCTUnwrap(SessionChapterRequest(task: row, features: features, local: true))
            let data = Data("""
            {"state":"ready","host_id":"fixture-host","task_id":"fixture-task","session_id":"fixture-wrapper",
             "trail_session_id":"claude:82ad9c90e8efc1122ff0194a","source":"supplied_digests",
             "chapters":[{"first_turn":1,"last_turn":\(turn),"summary":"Private chapter."}],
             "latest_turn":{"turn":\(turn),"exchange_id":"\(exchange)","summary":"\(summary)"}}
            """.utf8)
            let history = try XCTUnwrap(request.read(data))
            let original = try XCTUnwrap(request.original(try XCTUnwrap(history.latestTurn)))
            var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
            fields["exchange_id"] = replyExchange ?? exchange
            fields["state"] = "ready"
            fields["response"] = text
            fields["source_revision"] = revision
            fields["attachments"] = [["id": String(repeating: "b", count: 64), "label": "Private name", "kind": attachment]]
            let bytes = try JSONSerialization.data(withJSONObject: fields)
            let reply = try JSONDecoder().decode(OriginalTurnRequest.self, from: bytes).read(bytes)
            let selection: NearbyTurn.Selection = kind == .png ? .png(try XCTUnwrap(reply.attachments.first), part: part) : .reply
            return try NearbyTurn.Source(visit: visit, owner: owner, row: row, features: features,
                                         history: history, original: original, reply: reply, selection: selection)
        }

        func approve() async throws -> NearbyTurn.Publisher {
            try await .approve(source(), reviewed: bytes, current: { try self.source() }) {
                self.readCount += 1
                self.reading = true
                defer { self.reading = false }
                if self.pause { try? await Task.sleep(for: .seconds(7)) }
                self.interrupt?()
                return self.transmitted ?? self.bytes
            }
        }
    }

    // spec[verify session.content.relay-opt-in] spec[verify session.summary.relay-form]
    // spec[verify session.turn.fold+4] spec[verify session.timeline.not-stored]
    @MainActor func testExactReplyRequiresItsOwnCodeAndOneTapThenDisappearsOnWithdrawal() async throws {
        let fixture = Fixture(kind: .reply)
        fixture.text = "Private **beginning**\n\n" + String(repeating: "é", count: 32_000) + "\n\n/end"
        fixture.text += String(repeating: "x", count: 65_536 - fixture.bytes.count)
        let publisher = try await fixture.approve()
        let binding = try fixture.source().binding
        let metadata = try await publisher.reply(nil)
        let raw = String(decoding: metadata, as: UTF8.self)
        for field in ["private", "fixture", "synthetic-account", "exchange", "attachment", fixture.revision,
                      String(repeating: "b", count: 64), "/end", "beginning"] {
            XCTAssertFalse(raw.localizedCaseInsensitiveContains(field))
        }
        XCTAssertThrowsError(try SharedChapterHistory.read(metadata, expand: nil))
        do {
            try await NearbyTurn.Reader().connect(using: { _ in metadata }, onClose: {})
            XCTFail("The image reader admitted a reply.")
        } catch {}
        let (host, viewer, reader) = try await link(publisher, binding: binding, kind: .reply)
        defer { viewer.close(); host.close() }
        let code = try XCTUnwrap(host.code)
        let port = try XCTUnwrap(host.port)
        try await reader.connect(using: viewer.update, onClose: viewer.close)
        let preview = try XCTUnwrap(reader.preview)
        XCTAssertEqual(preview.label, "Original reply from turn 5")
        XCTAssertEqual(preview.summary, fixture.summary)
        XCTAssertNil(host.code)
        XCTAssertNil(reader.response)
        let competing = try NearbyHistoryViewer(binding: binding, code: code, loopback: port, mode: .turnReply)
        defer { competing.close() }
        let limit = Task {
            try await Task.sleep(for: .seconds(2))
            competing.close()
        }
        defer { limit.cancel() }
        do {
            _ = try await competing.update(expand: nil)
            XCTFail("A second viewer joined the same grant.")
        } catch {}
        XCTAssertEqual(fixture.readCount, 0)
        try await reader.open(preview)
        XCTAssertEqual(reader.response.map { Data($0.utf8) }, fixture.bytes)
        XCTAssertNil(reader.image)
        do {
            try await reader.open(preview)
            XCTFail("A second tap reused the grant.")
        } catch {}
        try await reader.refresh()
        XCTAssertEqual(fixture.readCount, 1)
        host.close()
        let until = ContinuousClock.now + .seconds(3)
        while reader.preview != nil && ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(reader.preview)
        XCTAssertNil(reader.response)
        fixture.text += "x"
        XCTAssertThrowsError(try fixture.source())
    }

    // spec[verify session.live.revocation] spec[verify session.content.relay-opt-in]
    @MainActor func testChangedApprovalDuringReplyReadRejectsEvenCanonicallyEquivalentText() async throws {
        for change in 0..<9 {
            let fixture = Fixture(kind: .reply)
            fixture.text = "Checked caf\u{e9}."
            let publisher = try await fixture.approve()
            let reader = NearbyTurn.Reader(kind: .reply)
            try await reader.connect(using: publisher.reply, onClose: publisher.close)
            let preview = try XCTUnwrap(reader.preview)
            fixture.interrupt = { [unowned fixture] in
                switch change {
                case 0: fixture.owner = "different"
                case 1: fixture.exchange = "different"
                case 2: fixture.revision = String(repeating: "c", count: 64)
                case 3: fixture.visit = UUID()
                case 4: fixture.transmitted = Data(repeating: 65, count: fixture.bytes.count)
                case 5: fixture.summary = "A new result."
                case 6: fixture.turn += 1
                case 7: fixture.text = "Checked cafe\u{301}."
                default: publisher.close()
                }
            }
            do {
                try await reader.open(preview)
                XCTFail("A changed reply survived case \(change).")
            } catch {}
            XCTAssertEqual(fixture.readCount, 1)
            XCTAssertNil(reader.response)
            XCTAssertNil(reader.preview)
        }
        let fixture = Fixture(kind: .reply)
        let publisher = try await fixture.approve()
        let reader = NearbyTurn.Reader(kind: .reply)
        try await reader.connect(using: publisher.reply, onClose: publisher.close)
        try await reader.open(XCTUnwrap(reader.preview))
        XCTAssertNotNil(reader.response)
        fixture.text += " Edited."
        do {
            try await reader.refresh()
            XCTFail("Edited original survived the heartbeat.")
        } catch {}
        XCTAssertNil(reader.response)
        XCTAssertNil(reader.preview)
    }

    // spec[verify session.content.relay-opt-in] spec[verify session.summary.relay-form]
    @MainActor func testReplyRejectsAnotherReceiptInvalidUTF8ControlsOrOversizeEvenWithMatchingDigest() async throws {
        let fixture = Fixture(kind: .reply)
        fixture.replyExchange = "not-this-turn"
        XCTAssertThrowsError(try fixture.source())
        fixture.replyExchange = nil
        fixture.text = " \n\t "
        XCTAssertThrowsError(try fixture.source())
        fixture.text = "Not\u{0}safe"
        XCTAssertThrowsError(try fixture.source())
        for body in [Data([0xff]), Data(" \t ".utf8), Data([65, 0]), Data(repeating: 65, count: 65_537)] {
            let digest = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
            let metadata = try JSONSerialization.data(withJSONObject: [
                "turn": 5, "kind": "reply", "summary": "Checked it.",
                "offer": ["first": 3 << 30, "sha256": digest, "bytes": body.count, "format": "text/markdown"]
            ], options: [.sortedKeys])
            let reader = NearbyTurn.Reader(kind: .reply)
            do {
                try await reader.connect(using: { $0 == nil ? metadata : body }, onClose: {})
                if body.count > 65_536 { XCTFail("Offered more than one bounded reply.") }
                if let preview = reader.preview { try await reader.open(preview) }
                XCTFail("Admitted invalid original bytes.")
            } catch {}
            XCTAssertNil(reader.preview)
            XCTAssertNil(reader.response)
        }
    }

    // spec[verify session.summary.relay-form] spec[verify session.live.revocation]
    // spec[verify summary.media.context] spec[verify session.attachment.verified]
    @MainActor func testOnlyOneApprovedImageCanFollowTheLatestTurn() async throws {
        let fixture = Fixture()
        let host = try await fixture.approve()
        defer { host.close() }
        let page = try await host.reply(nil)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: page) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["turn", "kind", "summary", "offer"])
        let text = String(decoding: page, as: UTF8.self)
        for field in ["private", "fixture", "synthetic-account", "exchange", "attachment_id", fixture.revision,
                      fixture.pixel.base64EncodedString()] {
            XCTAssertFalse(text.localizedCaseInsensitiveContains(field))
        }
        XCTAssertThrowsError(try SharedChapterHistory.read(page, expand: nil))
        let viewer = NearbyTurn.Reader()
        try await viewer.connect(using: host.reply, onClose: host.close)
        let preview = try XCTUnwrap(viewer.preview)
        XCTAssertEqual(preview.label, "PNG from turn 5")
        XCTAssertEqual(preview.summary, "Verified the chart.")
        XCTAssertNil(viewer.image)
        XCTAssertEqual(fixture.readCount, 0)
        try await viewer.open(preview)
        XCTAssertEqual(viewer.image?.width, 1)
        XCTAssertEqual(fixture.readCount, 1)
        fixture.turn = 6
        do {
            try await viewer.refresh()
            XCTFail("A new turn kept the previous image.")
        } catch {}
        XCTAssertNil(viewer.image)
        XCTAssertNil(viewer.preview)
    }

    // spec[verify session.attachment.verified] spec[verify session.content.relay-opt-in]
    @MainActor func testEncryptedFirstPageNeedsOneTapAndAnUnchangedWholePDF() async throws {
        let renderer = try PDFPreviewFixture.executable()
        let original = try PDFPreviewFixture.pdf()
        let edited = try PDFPreviewFixture.pdf(lastPage: CGColor(gray: 0.5, alpha: 1))
        let first = try XCTUnwrap(TurnImage(.pdf(original), renderer: renderer))
        let samePage = try XCTUnwrap(TurnImage(.pdf(edited), renderer: renderer))
        XCTAssertEqual(first.part, .firstPage)
        let approved = try await TurnOffer.encode(first.image)
        let other = try await TurnOffer.encode(samePage.image)
        XCTAssertEqual(approved, other)
        XCTAssertNotEqual(original, edited)
        XCTAssertNil(TurnImage(.pdf(try PDFPreviewFixture.pdf(password: true)), renderer: renderer))
        for changed in [false, true] {
            let fixture = Fixture()
            fixture.attachment = "document"
            fixture.part = first.part
            let publisher = try await NearbyTurn.Publisher.approve(fixture.source(), reviewed: approved,
                current: { try fixture.source() }) {
                fixture.readCount += 1
                return try await first.checkedPNG(.pdf(changed ? edited : original))
            }
            let (host, viewer, reader) = try await link(publisher, binding: fixture.source().binding)
            defer { viewer.close(); host.close() }
            try await reader.connect(using: viewer.update, onClose: viewer.close)
            let preview = try XCTUnwrap(reader.preview)
            XCTAssertEqual(preview.label, "First PDF page from turn 5")
            XCTAssertEqual(preview.summary, fixture.summary)
            XCTAssertNil(reader.image)
            XCTAssertEqual(fixture.readCount, 0)
            if changed {
                do {
                    try await reader.open(preview)
                    XCTFail("Editing only the second page should still withdraw the preview.")
                } catch {}
                XCTAssertNil(reader.preview)
            } else {
                try await reader.open(preview)
                let image = try XCTUnwrap(reader.image)
                XCTAssertEqual(image.width, 1280)
                XCTAssertEqual(image.height, 640)
                let color = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                color.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                let pixel = try XCTUnwrap(color.data).assumingMemoryBound(to: UInt8.self)
                XCTAssertGreaterThan(pixel[0], 220)
                XCTAssertLessThan(pixel[2], 32)
                XCTAssertNil(reader.response)
                reader.close()
            }
            XCTAssertNil(reader.image)
            XCTAssertEqual(fixture.readCount, 1)
        }
    }

    // spec[verify session.live.revocation] spec[verify session.summary.relay-form]
    @MainActor func testImagePartIsBoundToTheReviewedAttachmentAndCannotChangeDuringReading() async throws {
        let fixture = Fixture()
        fixture.part = .firstPage
        XCTAssertThrowsError(try fixture.source())
        fixture.attachment = "document"
        XCTAssertNoThrow(try fixture.source())
        fixture.part = nil
        XCTAssertThrowsError(try fixture.source())
        fixture.part = .firstFrame
        for kind in ["document", "diagram", "video", "audio"] {
            fixture.attachment = kind
            XCTAssertThrowsError(try fixture.source())
        }
        fixture.attachment = "image"
        let publisher = try await fixture.approve()
        let encoded = try await publisher.reply(nil)
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["turn", "kind", "summary", "offer", "part"])
        XCTAssertEqual(fields["part"] as? String, "firstFrame")
        fields["part"] = "firstPage"
        let reader = NearbyTurn.Reader()
        try await reader.connect(using: { _ in fixture.transmitted ?? encoded }, onClose: publisher.close)
        XCTAssertEqual(reader.preview?.label, "First frame from turn 5")
        fixture.transmitted = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        do {
            try await reader.refresh()
            XCTFail("The same pixels acquired a different label.")
        } catch {}
        XCTAssertNil(reader.preview)
        XCTAssertEqual(fixture.readCount, 0)
    }

    // spec[verify session.live.revocation] spec[verify session.summary.relay-form]
    @MainActor func testReceiptsMustBelongToTheSameByteExactOriginal() async throws {
        let fixture = Fixture()
        fixture.exchange = "caf\u{e9}"
        fixture.replyExchange = "cafe\u{301}"
        XCTAssertThrowsError(try fixture.source())
        fixture.replyExchange = nil
        XCTAssertNoThrow(try fixture.source())
        for change in 0..<7 {
            let item = Fixture()
            item.summary = "Checked the caf\u{e9} chart."
            let host = try await item.approve()
            let viewer = NearbyTurn.Reader()
            try await viewer.connect(using: host.reply, onClose: host.close)
            let preview = try XCTUnwrap(viewer.preview)
            item.interrupt = { [unowned item] in
                switch change {
                case 0: item.owner = "different"
                case 1: item.exchange = "different"
                case 2: item.revision = String(repeating: "c", count: 64)
                case 3: item.visit = UUID()
                case 4: item.pixel[0] ^= 1
                case 5: item.summary = "Checked the cafe\u{301} chart."
                default: host.close()
                }
            }
            do {
                try await viewer.open(preview)
                XCTFail("A changed approval survived case \(change).")
            } catch {}
            XCTAssertEqual(item.readCount, 1)
            XCTAssertNil(viewer.image)
            XCTAssertNil(viewer.preview)
        }
    }

    // spec[verify session.attachment.verified] spec[verify session.content.relay-opt-in]
    @MainActor func testRejectMalformedOffersAndUnreviewedRequests() async throws {
        for data in [Data(), Data([137, 80, 78, 71, 13, 10, 26, 10]), Data("<svg/>".utf8),
                     Data(repeating: 0, count: NearbyFilePreview.blockSize + 1)] {
            let fixture = Fixture()
            fixture.pixel = data
            do {
                _ = try await fixture.approve()
                XCTFail("Offered invalid PNG data.")
            } catch {}
        }
        let fixture = Fixture()
        for request in [1, 1 << 31, 3 << 30, Int(UInt32.max)] {
            let host = try await fixture.approve()
            do {
                _ = try await host.reply(request)
                XCTFail("A direct request reached unadvertised bytes.")
            } catch {}
        }
        XCTAssertEqual(fixture.readCount, 0)
        let host = try await fixture.approve()
        defer { host.close() }
        let body = try await host.reply(nil)
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let legacy = Data(#"{"chapters":[{"first":1,"last":1}],"latest":"Ready.","pending":false}"#.utf8)
        XCTAssertNoThrow(try SharedChapterHistory.read(legacy, expand: nil))
        do {
            try await NearbyTurn.Reader().connect(using: { _ in legacy }, onClose: {})
            XCTFail("A v1 page entered the image visit.")
        } catch {}
        for (key, value) in [("kind", "svg" as Any), ("turn", 0), ("summary", "/private/path"), ("name", "private")] {
            var page = parsed
            page[key] = value
            let altered = try JSONSerialization.data(withJSONObject: page, options: [.sortedKeys])
            let viewer = NearbyTurn.Reader()
            var closed = false
            do {
                try await viewer.connect(using: { _ in altered }, onClose: { closed = true })
                XCTFail("Admitted malformed field \(key).")
            } catch {}
            XCTAssertTrue(closed)
            XCTAssertNil(viewer.preview)
        }
        let viewer = NearbyTurn.Reader()
        try await viewer.connect(using: { index in
            if index == nil { return body }
            return Data(repeating: 0, count: fixture.pixel.count)
        }, onClose: {})
        let preview = try XCTUnwrap(viewer.preview)
        do {
            try await viewer.open(preview)
            XCTFail("Received a different PNG with the approved length.")
        } catch {}
        XCTAssertNil(viewer.preview)
        XCTAssertNil(viewer.image)
        let image = try await host.reply(3 << 30)
        XCTAssertEqual(image, fixture.pixel)
        do {
            _ = try await host.reply(3 << 30)
            XCTFail("A second block escaped from a one-block visit.")
        } catch {}
        XCTAssertEqual(fixture.readCount, 1)
    }

    @MainActor private func link(_ publisher: NearbyTurn.Publisher, binding: Data, kind: NearbyTurn.Kind = .png,
                                 ownerBinding: Data? = nil, issued: Date = Date()) async throws
        -> (NearbyHistoryHost, NearbyHistoryViewer, NearbyTurn.Reader) {
        let mode: HistoryInvitation.Mode = kind == .png ? .turnPNG : .turnReply
        let host = try NearbyHistoryHost(binding: binding, loopback: true, mode: mode,
                                         issued: issued, read: publisher.reply)
        host.onClose = publisher.close
        do {
            let until = ContinuousClock.now + .seconds(4)
            while host.port == nil && ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(10)) }
            let port = try XCTUnwrap(host.port)
            let code = try XCTUnwrap(host.code)
            XCTAssertThrowsError(try NearbyHistoryViewer(binding: binding, code: code, loopback: port))
            let viewer = try NearbyHistoryViewer(binding: ownerBinding ?? binding, code: code,
                                                  loopback: port, mode: mode)
            let reader = NearbyTurn.Reader(kind: kind)
            viewer.onClose = { [weak reader] in reader?.close() }
            return (host, viewer, reader)
        } catch {
            host.close()
            throw error
        }
    }

    // spec[verify digest.sealed+2] spec[verify session.live.revocation]
    @MainActor func testEncryptedVisitRequiresFreshApprovalAndTapAfterRevocation() async throws {
        let fixture = Fixture()
        var prior: NearbyTurn.Reader.Preview?
        for index in 0..<2 {
            let publisher = try await fixture.approve()
            let (host, viewer, reader) = try await link(publisher, binding: fixture.source().binding)
            defer { viewer.close(); host.close() }
            try await reader.connect(using: viewer.update, onClose: viewer.close)
            XCTAssertNil(host.code)
            let preview = try XCTUnwrap(reader.preview)
            XCTAssertEqual(preview.turn, 5)
            XCTAssertNil(reader.image)
            if let prior {
                XCTAssertNotEqual(prior.id, preview.id)
                do {
                    try await reader.open(prior)
                    XCTFail("An old tap crossed the new visit.")
                } catch {}
            }
            XCTAssertEqual(fixture.readCount, index)
            try await reader.open(preview)
            XCTAssertEqual(reader.image?.width, 1)
            XCTAssertEqual(fixture.readCount, index + 1)
            prior = preview
            host.close()
            let until = ContinuousClock.now + .seconds(3)
            while reader.preview != nil && ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertNil(reader.image)
            XCTAssertNil(reader.preview)
            fixture.visit = UUID()
        }
    }

    @MainActor func testWrongAccountAndExpiredCodeCannotReadThePNG() async throws {
        let fixture = Fixture()
        let binding = try fixture.source().binding
        let other = Fixture()
        other.owner = "unrelated"
        do {
            let publisher = try await fixture.approve()
            let (host, viewer, reader) = try await link(publisher, binding: binding, ownerBinding: other.source().binding)
            defer { viewer.close(); host.close() }
            do {
                try await reader.connect(using: viewer.update, onClose: viewer.close)
                XCTFail("Wrong account received a page.")
            } catch {}
            XCTAssertNil(reader.preview)
        }
        let publisher = try await fixture.approve()
        let (host, viewer, reader) = try await link(publisher, binding: binding, issued: Date().addingTimeInterval(-118))
        defer { viewer.close(); host.close() }
        var retired = false
        host.onClose = { publisher.close(); retired = true }
        try await reader.connect(using: viewer.update, onClose: viewer.close)
        XCTAssertNotNil(reader.preview)
        // The phone and the host enforce their own deadlines. Neither side
        // can assume the other has already received the socket close.
        let until = ContinuousClock.now + .seconds(4)
        while (!retired || reader.preview != nil) && ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(retired)
        XCTAssertNil(reader.preview)
        XCTAssertNil(reader.image)
        XCTAssertEqual(fixture.readCount, 0)
        do {
            _ = try await publisher.reply(nil)
            XCTFail("An expired publisher answered a new request.")
        } catch {}
    }

    // spec[verify session.live.revocation] spec[verify digest.sealed+2]
    @MainActor func testCancellingWhileTheHostReadsAlsoRetiresTheHostApproval() async throws {
        let fixture = Fixture()
        fixture.pause = true
        let publisher = try await fixture.approve()
        let (host, viewer, reader) = try await link(publisher, binding: fixture.source().binding)
        defer { viewer.close(); host.close() }
        try await reader.connect(using: viewer.update, onClose: viewer.close)
        let preview = try XCTUnwrap(reader.preview)
        let opening = Task { try await reader.open(preview) }
        let until = ContinuousClock.now + .seconds(4)
        while !fixture.reading && ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(fixture.reading)
        opening.cancel()
        do {
            try await opening.value
            XCTFail("A cancelled read presented content.")
        } catch {}
        let stopped = ContinuousClock.now + .seconds(2)
        while fixture.reading && ContinuousClock.now < stopped { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(fixture.reading)
        XCTAssertNil(reader.preview)
        XCTAssertNil(reader.image)
        XCTAssertEqual(fixture.readCount, 1)
    }
}
