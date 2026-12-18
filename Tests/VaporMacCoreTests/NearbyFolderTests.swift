// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class NearbyFolderTests: XCTestCase, @unchecked Sendable {
    let scope = FieldSubject(kind: .session, id: "row", host: "fixture", project: "demo")
    let visit = UUID()
    let first = NearbyFolder.first

    func testFolderSlotsAndItemBoundsAreDisjointFromSingleFilesAndArticles() throws {
        XCTAssertFalse(NearbyFolder.Offer(start: first - NearbyFolder.span).valid)
        XCTAssertFalse(NearbyFolder.Offer(start: first + 1).valid)
        XCTAssertFalse(NearbyFolder.Offer(start: Int.max).valid)
        let last = NearbyFolder.Offer(start: 1 << 32 - NearbyFolder.span)
        XCTAssertTrue(last.valid)
        let base = last.start + NearbyFolder.span - NearbyFolder.stride
        XCTAssertTrue(NearbyFilePreview.Offer.matches(base))
        XCTAssertFalse(NearbyReading.Offer.isArticle(base))
        let files = (1...16).map { index in
            NearbyFilePreview.Offer(format: .text, bytes: 4 * 1024 * 1024,
                                    sha256: String(repeating: "a", count: 64), first: base + index * 16)
        }
        let items = files.enumerated().map { index, file in
            NearbyFolder.Page.Item(name: "report\(index)", id: file.first, file: file)
        }
        let page = NearbyFolder.Page(name: "Drafts", items: items, limited: true, base: base, parent: true, more: true)
        XCTAssertTrue(page.valid(for: last, after: base - NearbyFolder.stride))
        XCTAssertFalse(page.valid(for: last, after: base))
        XCTAssertFalse(page.valid(for: .init(start: first), after: -1))
        XCTAssertTrue(files.allSatisfy { !$0.valid && $0.length(15) == 256 * 1024 && $0.length(16) == 0 })
        let slots = Set(items.flatMap { Array($0.id..<$0.id + 16) })
        XCTAssertEqual(slots.count, 256)
        XCTAssertFalse(slots.contains(try XCTUnwrap(page.up)))
        XCTAssertFalse(slots.contains(try XCTUnwrap(page.next)))
        XCTAssertLessThan(try XCTUnwrap(slots.max()), Int(UInt32.max))
    }

    @MainActor func testHostilePageNeverOffersPathsOrAReusedSlot() async throws {
        let grant = NearbyFolder.Offer(start: first)
        let phone = NearbyFilePreview.Reader()
        func reject(_ items: [NearbyFolder.Page.Item], base: Int? = nil) throws {
            phone.update(nil, folder: grant)
            phone.open()
            let page = NearbyFolder.Page(name: "Selected folder", items: items, limited: false,
                                         base: base ?? first, parent: false, more: false)
            let bytes = try JSONEncoder().encode(page)
            let request = try XCTUnwrap(phone.pending)
            XCTAssertThrowsError(try phone.receive(bytes, for: request))
            XCTAssertFalse(phone.available || phone.expanded)
            XCTAssertNil(phone.page)
            XCTAssertNil(phone.pending)
        }
        for bad in ["", ".secret", "..", "a/b", "a\\b", "a:b", "a\nb", "\u{202E}txt", "\u{2028}",
                    "  ", String(repeating: "á", count: 128)] {
            try reject([.init(name: bad, id: first + 16, file: nil)])
        }
        try reject([.init(name: "A", id: first + 16, file: nil), .init(name: "A", id: first + 32, file: nil)])
        try reject([.init(name: "A", id: first + 2, file: nil)])
        try reject([.init(name: "A", id: first + 16, file: .init(format: .png, bytes: 5,
                   sha256: String(repeating: "9", count: 64), first: first + 32))])
        try reject([.init(name: "A", id: first + 16, file: .init(format: .png, bytes: 5, name: "B",
                   sha256: String(repeating: "9", count: 64), first: first + 16))])
        try reject([], base: Int.max)
        try reject([], base: first + NearbyFolder.span)
        try reject([], base: first + 1)
        phone.update(nil, folder: grant)
        phone.open()
        let request = try XCTUnwrap(phone.pending)
        XCTAssertThrowsError(try phone.receive(Data(repeating: 32, count: NearbyFolder.pageLimit + 1), for: request))
        XCTAssertFalse(phone.available)
    }

    #if DEBUG
    @MainActor private final class Script: NearbyFolder.Channel {
        let root = String(repeating: "a", count: 32)
        let item = String(repeating: "b", count: 32)
        var beforeReturn: ((String) -> Void)?
        var corrupt: String?
        var closed = 0
        var calls: [String] = []

        func close() { closed += 1 }
        func exchange(_ line: Data) async throws -> Data {
            let command = try XCTUnwrap(try JSONSerialization.jsonObject(with: line) as? [String: Any])
            let op = try XCTUnwrap(command["op"] as? String)
            calls.append(op)
            XCTAssertEqual(closed, 0)
            XCTAssertFalse(String(decoding: line, as: UTF8.self).contains("memo"))
            let handle = op == corrupt ? item : root
            let result: [String: Any]
            switch op {
            case "open", "list":
                if op == "list" { XCTAssertEqual(command["handle"] as? String, root) }
                let file: [String: Any] = ["kind": "file", "name": "memo", "handle": item,
                                            "bytes": 5, "mime": "text/plain",
                                            "sha256": "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"]
                result = ["kind": "page", "handle": handle, "name": "Selected folder",
                          "limited": false, "path": "/private/never-forward", "entries": [file]]
            case "check":
                result = ["kind": "current", "handle": handle]
            case "read":
                XCTAssertEqual(command["handle"] as? String, item)
                XCTAssertEqual(command["index"] as? Int, 0)
                result = ["kind": "block", "handle": op == corrupt ? root : item, "index": 0, "data": "aGVsbG8="]
            default:
                throw CocoaError(.coderInvalidValue)
            }
            let bytes = try JSONSerialization.data(withJSONObject: result)
            await Task.yield()
            beforeReturn?(op)
            return bytes
        }
    }

    // spec[verify session.live.revocation]
    @MainActor func testLeavingFilesClosesTheChildWhileOpeningTheFolder() async throws {
        final class Slow: NearbyFolder.Channel {
            var reply: CheckedContinuation<Data, Error>?
            var closed = false
            func exchange(_ line: Data) async throws -> Data {
                // Model a pending pipe read, which does not watch Task cancellation.
                try await withCheckedThrowingContinuation { reply = $0 }
            }
            func close() {
                closed = true
                reply?.resume(throwing: CancellationError())
                reply = nil
            }
        }
        let host = NearbyFilePreview.Publisher()
        let slow = Slow()
        host.attach(visit, subject: scope, folder: { _ in slow }) { _, _ in throw CancellationError() }
        let approval = Task { [scope, visit] in
            try await host.approveFolder(.fixture, subject: scope, visit: visit)
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while slow.reply == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        approval.cancel()
        while !slow.closed && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(slow.closed)
        slow.close()
        do {
            _ = try await approval.value
            XCTFail("The cancelled folder became available.")
        } catch is CancellationError {}
        XCTAssertFalse(host.sharing)
    }

    @MainActor func testLostScopeBetweenRequestAndReturnNeverSendsThePendingPageOrBlock() async throws {
        for target in ["open", "list", "read", "check"] {
            let host = NearbyFilePreview.Publisher()
            let script = Script()
            host.attach(visit, subject: scope, folder: { _ in script }) { _, _ in throw CancellationError() }
            script.beforeReturn = { [weak host, visit] op in
                if op == target { host?.endFolder(visit: visit) }
            }
            do {
                let grant = try await host.approveFolder(.fixture, subject: scope, visit: visit)
                XCTAssertNotEqual(target, "open")
                if target == "check" {
                    let kept = await host.confirmedFolder(visit: visit)
                    XCTAssertNil(kept)
                } else {
                    let listed = await host.frame(grant.start, visit: visit)
                    if target == "list" {
                        XCTAssertTrue(listed.isEmpty)
                    } else {
                        let text = String(decoding: listed, as: UTF8.self)
                        XCTAssertTrue(text.contains("memo"))
                        for hidden in ["/private", "never-forward", script.root, script.item, "handle"] {
                            XCTAssertFalse(text.contains(hidden))
                        }
                        let payload = await host.frame(grant.start + 16, visit: visit)
                        XCTAssertTrue(payload.isEmpty)
                    }
                }
            } catch is CancellationError {
                XCTAssertEqual(target, "open")
            }
            XCTAssertFalse(host.sharing)
            XCTAssertEqual(script.closed, 1)
            let prior = script.calls
            let old = await host.frame(first, visit: visit)
            XCTAssertTrue(old.isEmpty)
            XCTAssertEqual(script.calls, prior)
            host.detach(visit)
            XCTAssertEqual(script.closed, 1)
        }
    }

    @MainActor func testWrongHostHandleFailsClosedAtEveryStep() async throws {
        for target in ["open", "list", "read", "check"] {
            let host = NearbyFilePreview.Publisher()
            let script = Script()
            script.corrupt = target
            host.attach(visit, subject: scope, folder: { _ in script }) { _, _ in throw CancellationError() }
            do {
                let grant = try await host.approveFolder(.fixture, subject: scope, visit: visit)
                if target == "check" {
                    let kept = await host.confirmedFolder(visit: visit)
                    XCTAssertNil(kept)
                } else {
                    let page = await host.frame(grant.start, visit: visit)
                    if target == "read" {
                        XCTAssertFalse(page.isEmpty)
                        let wrong = await host.frame(grant.start + 16, visit: visit)
                        XCTAssertTrue(wrong.isEmpty)
                    } else {
                        XCTAssertTrue(page.isEmpty)
                    }
                }
            } catch { XCTAssertEqual(target, "open") }
            XCTAssertEqual(script.closed, 1)
            XCTAssertFalse(host.sharing)
        }
    }

    @MainActor func testSessionScopeAndDigestCheckedBeforeDisplay() async throws {
        let phone = NearbyFilePreview.Reader()
        let host = NearbyFilePreview.Publisher()
        let script = Script()
        host.attach(visit, subject: scope, folder: { _ in script }) { _, _ in throw CancellationError() }
        let other = FieldSubject(kind: .session, id: "row", host: "other", project: "demo")
        XCTAssertNil(host.canShareFolder(for: other))
        do {
            _ = try await host.approveFolder(.fixture, subject: other, visit: visit)
            XCTFail("A host change must invalidate the original approval.")
        } catch is CancellationError {}
        XCTAssertTrue(script.calls.isEmpty)
        let grant = try await host.approveFolder(.fixture, subject: scope, visit: visit)
        phone.update(nil, folder: grant)
        phone.open()
        let page = try XCTUnwrap(phone.pending)
        try phone.receive(await host.frame(page.index, visit: visit), for: page)
        phone.choose(try XCTUnwrap(phone.page?.items.first?.id))
        let block = try XCTUnwrap(phone.pending)
        let beyondEnd = await host.frame(block.index + 1, visit: visit)
        XCTAssertTrue(beyondEnd.isEmpty)
        XCTAssertEqual(script.calls, ["open", "list"])
        let hello = await host.frame(block.index, visit: visit)
        XCTAssertEqual(hello, Data("hello".utf8))
        XCTAssertThrowsError(try phone.receive(Data("other".utf8), for: block))
        XCTAssertFalse(phone.available || phone.expanded)
        XCTAssertNil(phone.content)
        host.withdraw(grant)
        XCTAssertEqual(script.closed, 1)
    }

    @MainActor func testNestedVisitReturnsToFolderPaginatesAndWithdraws() async throws {
        let host = NearbyFilePreview.Publisher()
        let phone = NearbyFilePreview.Reader()
        let grant = try await NearbyFolder.example(host, visit: visit, subject: scope)
        let invite = try JSONSerialization.jsonObject(with: JSONEncoder().encode(grant)) as? [String: Int]
        XCTAssertEqual(invite, ["start": first])
        phone.update(nil, folder: grant)
        let panel = try XCTUnwrap(PhonePanelOffer(links: NearbyReading.Reader(), files: phone, subject: scope, current: { true }))
        XCTAssertEqual(panel.title, "Shared folder")
        XCTAssertNil(phone.pending)
        XCTAssertNil(phone.page)
        let links = NearbyReading.Reader()
        let active = try XCTUnwrap(PhonePanelOffer(links: links, files: phone, subject: scope, current: { true }))
        XCTAssertTrue(active.open(in: scope))
        func advance() async throws {
            let id = try XCTUnwrap(phone.pending)
            let result = await host.frame(id.index, visit: visit)
            XCTAssertFalse(String(decoding: result, as: UTF8.self).contains(String(repeating: "1", count: 32)))
            try phone.receive(result, for: id)
        }
        let wrong = await host.frame(first, visit: UUID())
        XCTAssertTrue(wrong.isEmpty)
        try await advance()
        let initial = try XCTUnwrap(phone.page)
        XCTAssertEqual(initial.items.map(\.name), ["Drafts"])
        let child = try XCTUnwrap(initial.items.first)
        phone.choose(child.id + 1)
        XCTAssertNil(phone.pending)
        phone.choose(child.id)
        try await advance()
        let nested = try XCTUnwrap(phone.page)
        XCTAssertEqual(nested.name, "Drafts")
        let stale = await host.frame(child.id, visit: visit)
        XCTAssertTrue(stale.isEmpty)
        let file = try XCTUnwrap(nested.items.first)
        phone.choose(file.id)
        try await advance()
        XCTAssertEqual(phone.content, Data("Ready for the second review.".utf8))
        let current = await host.confirmedFolder(visit: visit)
        XCTAssertEqual(current, grant)
        phone.backToFolder()
        XCTAssertNil(phone.content)
        XCTAssertNil(phone.selected)
        XCTAssertEqual(phone.page, nested)
        phone.choose(try XCTUnwrap(nested.up))
        try await advance()
        phone.choose(try XCTUnwrap(phone.page?.next))
        try await advance()
        XCTAssertEqual(phone.page?.items.first?.name, "Archives")
        phone.choose(try XCTUnwrap(phone.page?.items.first?.id))
        try await advance()
        XCTAssertEqual(phone.page?.items, [])
        XCTAssertEqual(phone.page?.limited, true)
        phone.collapse()
        XCTAssertNil(phone.page)
        phone.open()
        try await advance()
        XCTAssertEqual(phone.page?.name, "Selected folder")
        host.detach(visit)
        phone.update(nil, folder: await host.confirmedFolder(visit: visit))
        XCTAssertFalse(phone.expanded || phone.available || active.open(in: scope))
        XCTAssertNil(phone.page)
        XCTAssertNil(phone.content)
    }

    // spec[verify files.preview.from-paired-host] spec[verify session.live.revocation]
    @MainActor func testWithdrawAndReconnectWithIdenticalSlotsDiscardPendingReplies() async throws {
        let phone = NearbyFilePreview.Reader()
        let links = NearbyReading.Reader()
        let firstHost = NearbyFilePreview.Publisher()
        let firstGrant = try await NearbyFolder.example(firstHost, visit: visit, subject: scope)
        phone.update(nil, folder: firstGrant)
        let staleTab = try XCTUnwrap(PhonePanelOffer(links: links, files: phone, subject: scope, current: { true }))
        XCTAssertTrue(staleTab.open(in: scope))
        let old = try XCTUnwrap(phone.pending)
        let held = await firstHost.frame(old.index, visit: visit)
        firstHost.withdraw(firstGrant)
        phone.update(nil, folder: await firstHost.confirmedFolder(visit: visit))
        XCTAssertFalse(phone.available || phone.expanded)
        XCTAssertNil(phone.pending)

        let next = UUID()
        let freshHost = NearbyFilePreview.Publisher()
        let secondGrant = try await NearbyFolder.example(freshHost, visit: next, subject: scope)
        XCTAssertEqual(firstGrant, secondGrant)
        phone.update(nil, folder: secondGrant)
        XCTAssertFalse(staleTab.open(in: scope))
        XCTAssertNil(phone.pending)
        phone.open()
        let request = try XCTUnwrap(phone.pending)
        XCTAssertEqual(old.index, request.index)
        XCTAssertNotEqual(old, request)
        try phone.receive(held, for: old)
        try phone.receive(Data(), for: old)
        try phone.receive(held, for: request.index)
        XCTAssertNil(phone.request)
        XCTAssertNil(phone.page)
        XCTAssertEqual(phone.pending, request)
        try phone.receive(await freshHost.frame(request.index, visit: next), for: request)
        XCTAssertEqual(phone.page?.name, "Selected folder")

        phone.choose(try XCTUnwrap(phone.page?.items.first?.id))
        let drafts = try XCTUnwrap(phone.pending)
        try phone.receive(await freshHost.frame(drafts.index, visit: next), for: drafts)
        let item = try XCTUnwrap(phone.page?.items.first)
        phone.choose(item.id)
        let opened = try XCTUnwrap(phone.pending)
        let file = await freshHost.frame(opened.index, visit: next)
        phone.backToFolder()
        phone.choose(item.id)
        let again = try XCTUnwrap(phone.pending)
        XCTAssertEqual(again.index, opened.index)
        XCTAssertNotEqual(again, opened)
        try phone.receive(file, for: opened)
        XCTAssertNil(phone.content)
        XCTAssertEqual(phone.pending, again)
        try phone.receive(await freshHost.frame(again.index, visit: next), for: again)
        XCTAssertEqual(phone.content, Data("Ready for the second review.".utf8))

        freshHost.detach(next)
        phone.update(nil)
        try phone.receive(file, for: again)
        XCTAssertNil(phone.content)
        XCTAssertNil(phone.selected)
        XCTAssertNil(phone.page)
        XCTAssertFalse(phone.available || phone.expanded)
    }

    @MainActor func testReplayAndReplacedGrantCannotReopenData() async throws {
        let phone = NearbyFilePreview.Reader()
        let host = NearbyFilePreview.Publisher()
        let one = try await NearbyFolder.example(host, visit: visit, subject: scope)
        phone.update(nil, folder: one)
        phone.open()
        let initial = try XCTUnwrap(phone.pending)
        let bytes = await host.frame(initial.index, visit: visit)
        try phone.receive(bytes, for: initial)
        phone.collapse()
        phone.open()
        let reopened = try XCTUnwrap(phone.pending)
        XCTAssertThrowsError(try phone.receive(bytes, for: reopened))
        XCTAssertFalse(phone.available)
        let next = UUID()
        let two = try await NearbyFolder.example(host, visit: next, subject: scope)
        host.endFolder(visit: visit)
        host.withdraw(one)
        host.detach(visit)
        let current = await host.confirmedFolder(visit: next)
        XCTAssertEqual(current, two)
        phone.update(nil, folder: two)
        phone.open()
        let stale = await host.frame(first, visit: next)
        XCTAssertTrue(stale.isEmpty)
        try phone.receive(bytes, for: initial)
        XCTAssertNil(phone.page)
        XCTAssertEqual(phone.pending?.index, two.start)
        let single = NearbyFilePreview.Offer(format: .png, bytes: 1, sha256: String(repeating: "1", count: 64),
                                             first: 3 << 30)
        phone.update(single, folder: two)
        XCTAssertFalse(phone.available || phone.expanded)
        host.endFolder(visit: next)
        XCTAssertFalse(host.sharing)
    }
    #endif
}
