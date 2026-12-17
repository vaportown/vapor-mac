// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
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
        var pixel = Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!

        func source() throws -> NearbyTurnImage.Source {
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
            fields["response"] = "Private original."
            fields["source_revision"] = revision
            fields["attachments"] = [["id": String(repeating: "b", count: 64), "label": "Private name", "kind": "image"]]
            let bytes = try JSONSerialization.data(withJSONObject: fields)
            let reply = try JSONDecoder().decode(OriginalTurnRequest.self, from: bytes).read(bytes)
            return try NearbyTurnImage.Source(visit: visit, owner: owner, row: row, features: features,
                                              history: history, original: original, reply: reply,
                                              attachment: XCTUnwrap(reply.attachments.first))
        }

        func approve() async throws -> NearbyTurnImage.Publisher {
            try await .approve(source(), png: pixel, current: { try self.source() }) {
                self.readCount += 1
                self.reading = true
                defer { self.reading = false }
                if self.pause { try? await Task.sleep(for: .seconds(7)) }
                self.interrupt?()
                return self.pixel
            }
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
        let viewer = NearbyTurnImage.Reader()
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
            let viewer = NearbyTurnImage.Reader()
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
            try await NearbyTurnImage.Reader().connect(using: { _ in legacy }, onClose: {})
            XCTFail("A v1 page entered the image visit.")
        } catch {}
        for (key, value) in [("kind", "svg" as Any), ("turn", 0), ("summary", "/private/path"), ("name", "private")] {
            var page = parsed
            page[key] = value
            let altered = try JSONSerialization.data(withJSONObject: page, options: [.sortedKeys])
            let viewer = NearbyTurnImage.Reader()
            var closed = false
            do {
                try await viewer.connect(using: { _ in altered }, onClose: { closed = true })
                XCTFail("Admitted malformed field \(key).")
            } catch {}
            XCTAssertTrue(closed)
            XCTAssertNil(viewer.preview)
        }
        let viewer = NearbyTurnImage.Reader()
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

    @MainActor private func link(_ publisher: NearbyTurnImage.Publisher, binding: Data,
                                 ownerBinding: Data? = nil, issued: Date = Date()) async throws
        -> (NearbyHistoryHost, NearbyHistoryViewer, NearbyTurnImage.Reader) {
        let host = try NearbyHistoryHost(binding: binding, loopback: true, mode: .turnPNG,
                                         issued: issued, read: publisher.reply)
        host.onClose = publisher.close
        do {
            let until = ContinuousClock.now + .seconds(4)
            while host.port == nil && ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(10)) }
            let port = try XCTUnwrap(host.port)
            let code = try XCTUnwrap(host.code)
            XCTAssertThrowsError(try NearbyHistoryViewer(binding: binding, code: code, loopback: port))
            let viewer = try NearbyHistoryViewer(binding: ownerBinding ?? binding, code: code,
                                                  loopback: port, mode: .turnPNG)
            let reader = NearbyTurnImage.Reader()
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
        var prior: NearbyTurnImage.Reader.Preview?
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
