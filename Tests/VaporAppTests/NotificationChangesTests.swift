// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import os
import XCTest
import VaporMacCore
@testable import VaporApp

private final class EventProbe: URLProtocol, @unchecked Sendable {
    static let requests = OSAllocatedUnfairLock(initialState: [URLRequest]())
    static let cancellations = OSAllocatedUnfairLock(initialState: 0)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests.withLock { $0.append(request) }
        guard let url = request.url, url.path == "/v2/events" else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        guard url.query?.contains("wait=0") == true else { return }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let body = #"{"host":"desk-K","log":"test","next":1,"head":8,"events":[]}"#
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {
        if request.url?.query?.contains("wait=10") == true {
            Self.cancellations.withLock { $0 += 1 }
        }
    }
}

@MainActor
final class NotificationChangesTests: XCTestCase {
    private typealias Page = NotificationEventPage
    private let changes = NotificationChanges()
    private var queue: [Page] = []
    private var requests: [UInt64?] = []
    private var cancelled = 0
    private var reads: [String: Int] = [:]
    private var allowed = true

    private func page(_ position: UInt64, _ events: [(UInt64, String, String)] = [],
                      log: String = "first", gap: Bool = false, host: String = "desk") throws -> Page {
        var payload: [String: Any] = ["host": host, "log": log, "next": position, "head": position]
        payload["events"] = events.map { sequence, kind, id in
            ["seq": sequence, "host": host, "type": "notification." + kind, "subject": "notification/" + id,
             "data": ["reason": "answered"]] as [String: Any]
        }
        if gap { payload["gap"] = ["from": 3, "to": 4] }
        return try JSONDecoder().decode(Page.self, from: JSONSerialization.data(withJSONObject: payload))
    }

    private func fetch(_ after: UInt64?) async throws -> Page {
        requests.append(after)
        defer { if Task.isCancelled { cancelled += 1 } }
        let limit = ContinuousClock.now + .seconds(6)
        while queue.isEmpty && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
        guard !queue.isEmpty else { throw URLError(.timedOut) }
        return queue.removeFirst()
    }

    private func wait(_ ready: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let limit = ContinuousClock.now + .seconds(3)
        while !ready() && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(ready(), file: file, line: line)
    }

    private func reader(_ id: String?) -> Task<Void, Never> {
        let stream = changes.subscribe(id, host: "desk", current: { self.allowed }) { try await self.fetch($0) }
        return Task {
            for await _ in stream { reads[id ?? "list", default: 0] += 1 }
        }
    }

    func testOneReaderFollowsAllFormsAndRetiresWithTheLastView() async throws {
        let all = reader(nil), first = reader("ntf_one")
        defer { all.cancel(); first.cancel() }
        queue.append(try page(10))
        try await wait { self.requests == [nil, 10] && self.reads.count == 2 }
        let second = reader("ntf_two")
        defer { second.cancel() }
        try await wait { self.reads.count == 3 }
        queue.append(try page(11, [(11, "delivered", "ntf_one")]))
        try await wait { self.requests.last == 11 }
        XCTAssertEqual(Array(reads.values), [1, 1, 1])
        queue.append(try page(13, [(12, "answered", "ntf_one"), (13, "resolved", "ntf_one")]))
        try await wait { self.reads["list"] == 2 && self.reads["ntf_one"] == 2 }
        XCTAssertEqual(reads["list"], reads["ntf_one"])
        XCTAssertEqual(reads["ntf_two"], 1)
        first.cancel()
        all.cancel()
        queue.append(try page(14, [(14, "updated", "ntf_two")]))
        try await wait { self.reads["ntf_two"] == 2 && self.requests.last == 14 }
        XCTAssertEqual(requests, [nil, 10, 11, 13, 14])
        XCTAssertEqual(cancelled, 0)
        second.cancel()
        try await wait { self.cancelled == 1 }
    }

    func testHistoryLossAndLogReplacementRecheckEveryFormFromTheNewHead() async throws {
        let a = reader("ntf_one"), b = reader("ntf_two")
        defer { a.cancel(); b.cancel() }
        queue.append(try page(2))
        try await wait { self.reads == ["ntf_one": 1, "ntf_two": 1] }
        queue.append(try page(7, gap: true))
        try await wait { self.reads == ["ntf_one": 2, "ntf_two": 2] }
        queue.append(try page(1, log: "second"))
        try await wait { self.reads == ["ntf_one": 3, "ntf_two": 3] && self.requests.count == 4 }
        XCTAssertEqual(requests, [nil, 2, 7, 1])
        XCTAssertNil(try page(1).changes(since: ("first", 7)))
        XCTAssertThrowsError(try page(9, [(7, "resolved", "ntf_one")]).changes(since: ("first", 7)))
        XCTAssertThrowsError(try page(9, [(9, "resolved", "ntf_one"), (8, "updated", "ntf_one")]).changes(since: ("first", 7)))
        XCTAssertThrowsError(try page(9, [(9, "resolved", "ntf_one/path")]).changes(since: ("first", 7)))
    }

    func testLossOfAccessCancelsTheOutstandingWaitAndRetiresTheVisit() async throws {
        let first = reader("ntf_one")
        defer { first.cancel() }
        queue.append(try page(7))
        try await wait { self.requests == [nil, 7] && self.reads.count == 1 }
        let visit = changes.visit
        allowed = false
        changes.checkAccess()
        allowed = true
        try await wait { self.cancelled == 1 && self.reads["ntf_one"] == 2 }
        XCTAssertNotEqual(visit, changes.visit)
        let next = reader("ntf_two")
        defer { next.cancel() }
        queue.append(try page(12))
        try await wait { self.requests == [nil, 7, nil, 12] }
        XCTAssertEqual(reads["ntf_one"], 2)
    }

    func testPairedAndUnscopedReadersNeverOpenTheLocalFeed() async throws {
        let sentinel: @Sendable (String?) async throws -> NotificationFormList = { _ in throw CancellationError() }
        for (surface, hasList) in [("ios", false), ("ios", true), ("mac", false)] {
            let access = NotificationFormAccess(host: "desk", mountID: "phone", surface: surface, receiptKey: { _ in "" },
                list: hasList ? sentinel : nil, show: { _ in throw CancellationError() }, answer: { _, _ in throw CancellationError() })
            let guarded = access.observing(UUID()) { _ in
                XCTFail("Only the local Mac list may open an event reader")
                return AsyncStream { $0.finish() }
            }
            XCTAssertEqual(guarded.readerIdentity(for: "ntf_one"), access.identity(for: "ntf_one"))
            var initial = 0
            let watcher = Task { await guarded.follow("ntf_one") { initial += 1; return true } }
            defer { watcher.cancel() }
            try await wait { initial == 1 }
        }
    }

    func testHostChangePermissionLossAndQuitCancelOnlyTheLocalEventRequest() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [EventProbe.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let endpoint = DaemonEndpoint.defaultLocal.rawString
        let store = PoolStore(session: session,
                              environment: ["VAPOR_DAEMON_URL": endpoint, "VAPOR_MAC_LOG_PATH": "/dev/null"],
                              allowConnections: true)
        let first = "desk-K", next = "desk-\u{212A}"
        let features = ["local-notification-answer-v1", "events"]
        func setHost(_ id: String) {
            let row = HostSummary(hostId: id, name: "Desk", online: true, lastSeenSecs: 1, projectCount: 1, activeTasks: 1)
            PoolReducer.setHosts(state: &store.state, hosts: [row])
        }
        store.state.connection = .connected(hasInitialSnapshot: true)
        setHost(first)
        store.daemonFeatures = DaemonFeatures(version: "test", features: Array(features.prefix(1)), host: first)
        let old = try XCTUnwrap(store.notificationForms)
        XCTAssertEqual(old.readerIdentity(for: "ntf_one"), old.identity(for: "ntf_one"))
        store.daemonFeatures = DaemonFeatures(version: "test", features: features, host: first)
        for step in 0..<3 {
            EventProbe.requests.withLock { $0.removeAll() }
            EventProbe.cancellations.withLock { $0 = 0 }
            let access = try XCTUnwrap(store.notificationForms)
            XCTAssertEqual(access.identity(for: "ntf_one"), old.identity(for: "ntf_one"))
            XCTAssertNotEqual(access.readerIdentity(for: "ntf_one"), old.readerIdentity(for: "ntf_one"))
            var reads = 0
            let reader = Task { await access.follow("ntf_one") { reads += 1; return true } }
            defer { reader.cancel() }
            try await wait { EventProbe.requests.withLock { $0.count == 2 } && reads == 1 }
            let calls = EventProbe.requests.withLock { $0 }
            XCTAssertEqual(calls.map(\.url?.absoluteString), [
                endpoint + "/v2/events?type=notification.&after=0&limit=1&wait=0",
                endpoint + "/v2/events?type=notification.&after=8&limit=32&wait=10"
            ])
            for call in calls {
                XCTAssertEqual(call.httpMethod, "GET")
                XCTAssertNil(call.value(forHTTPHeaderField: "Authorization"))
                XCTAssertNil(call.httpBody)
                XCTAssertFalse(call.httpShouldHandleCookies)
                XCTAssertEqual(call.value(forHTTPHeaderField: "Cache-Control"), "no-store")
            }
            switch step {
            case 0:
                setHost(next)
                XCTAssertNil(store.notificationForms)
                setHost(first)
            case 1:
                store.daemonFeatures = DaemonFeatures(version: "test", features: ["events"], host: first)
                XCTAssertNil(store.notificationForms)
                store.daemonFeatures = DaemonFeatures(version: "test", features: features, host: first)
            default:
                store.notificationChanges.shutdown()
                XCTAssertNil(store.notificationForms)
            }
            try await wait { EventProbe.cancellations.withLock { $0 == 1 } }
            if step != 2 {
                let successor = try XCTUnwrap(store.notificationForms)
                XCTAssertNotEqual(access.readerIdentity(for: "ntf_one"), successor.readerIdentity(for: "ntf_one"))
            }
            XCTAssertEqual(EventProbe.requests.withLock { $0.count }, 2)
        }
    }

    func testUnexpectedEventHostCannotAdvanceTheCursor() async throws {
        let reader = reader("ntf_one")
        defer { reader.cancel() }
        queue.append(try page(8))
        try await wait { self.requests == [nil, 8] && self.reads.count == 1 }
        queue.append(try page(9, [(9, "resolved", "ntf_two")], host: "other"))
        try await wait { self.reads["ntf_one"] == 2 }
        XCTAssertEqual(requests, [nil, 8])
    }

    func testImmediateEmptyWaitFallsBackWithoutSpinning() async throws {
        let one = reader("ntf_one")
        defer { one.cancel() }
        queue.append(try page(9))
        try await wait { self.reads["ntf_one"] == 1 }
        queue.append(try page(9))
        try await wait { self.reads["ntf_one"] == 2 }
        XCTAssertEqual(requests, [nil, 9])
    }

    func testRepeatedGapAtTheCurrentHeadCannotSpinTheReader() async throws {
        let one = reader("ntf_one")
        defer { one.cancel() }
        queue.append(try page(9))
        try await wait { self.requests == [nil, 9] && self.reads["ntf_one"] == 1 }
        queue = try [page(9, gap: true), page(9, gap: true), page(9, gap: true)]
        try await wait { self.reads["ntf_one", default: 0] >= 2 }
        XCTAssertEqual(requests, [nil, 9])
        XCTAssertEqual(queue.count, 2)
    }

    func testASecondImmediateLogReplacementFallsBackAfterOneFreshRead() async throws {
        let one = reader("ntf_one")
        defer { one.cancel() }
        queue.append(try page(9))
        try await wait { self.reads["ntf_one"] == 1 }
        queue.append(try page(1, log: "second"))
        try await wait { self.requests == [nil, 9, 1] && self.reads["ntf_one"] == 2 }
        queue = try [page(9), page(1, log: "second")]
        try await wait { self.reads["ntf_one", default: 0] >= 3 }
        XCTAssertEqual(requests, [nil, 9, 1])
        XCTAssertEqual(queue.count, 1)
    }

    func testInterruptedScopedReadReleasesTheListenerBeforeRetry() async throws {
        let item = try JSONDecoder().decode(NotificationFormList.Item.self, from: Data(#"""
        {"id":"ntf_one","session_id":"build","title":"Review","updated":"first"}
        """#.utf8))
        let result = try JSONDecoder().decode(NotificationFormRecord.self, from: Data(#"""
        {"id":"ntf_one","session_id":"build","title":"Review","updated":"first",
         "state":"resolved","resolution":{"reason":"expired"}}
        """#.utf8))
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let local = NotificationFormAccess(host: "desk", mountID: "desk", surface: "mac", receiptKey: { _ in "" },
            list: { _ in throw CancellationError() }, show: { id in
                XCTAssertEqual(id, item.id)
                let first = attempts.withLock { $0 += 1; return $0 == 1 }
                if first { throw URLError(.networkConnectionLost) }
                return result
            }, answer: { _, _ in throw CancellationError() })
        let observed = local.observing(changes.visit) { id in
            XCTAssertEqual(id, item.id)
            return self.changes.subscribe(id, host: "desk", current: { self.allowed }) { try await self.fetch($0) }
        }
        let scoped = try XCTUnwrap(observed.sessionRequest(item, taskID: "build") { true })
        queue.append(try page(8))
        var reason: String?
        let watch = Task {
            await scoped.follow {
                do {
                    reason = try await scoped.show(item.id).resolution?.reason
                    return true
                } catch { return false }
            }
        }
        defer { watch.cancel() }
        try await wait { self.cancelled == 1 }
        XCTAssertEqual(requests, [nil, 8])
        XCTAssertEqual(attempts.withLock { $0 }, 1)
        queue.append(try page(13))
        let deadline = ContinuousClock.now + .seconds(8)
        while reason == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(reason, "expired")
        XCTAssertEqual(requests, [nil, 8, nil, 13])
        XCTAssertEqual(attempts.withLock { $0 }, 2)
        watch.cancel()
        try await wait { self.cancelled == 2 }
    }

    func testTwoWindowsKeepOneListReadAndReplayAChangeDuringTheFirstRead() async throws {
        let list = SessionRequestList()
        let queryCount = OSAllocatedUnfairLock(initialState: 0)
        let release = OSAllocatedUnfairLock(initialState: false)
        let page = try JSONDecoder().decode(NotificationFormList.self, from: Data(#"""
        {"needs_you":1,"items":[{"id":"ntf_one","session_id":"build","title":"Review build","updated":"first"}]}
        """#.utf8))
        let empty = try JSONDecoder().decode(NotificationFormList.self, from: Data(#"{"needs_you":0,"items":[]}"#.utf8))
        let local = NotificationFormAccess(host: "desk", mountID: "desk", surface: "mac", receiptKey: { _ in "" },
            list: { _ in
                let number = queryCount.withLock { $0 += 1; return $0 }
                if number == 1 {
                    let deadline = ContinuousClock.now + .seconds(6)
                    while !release.withLock({ $0 }) && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
                    return page
                }
                return empty
            }, show: { _ in throw CancellationError() }, answer: { _, _ in throw CancellationError() })
        let access = local.observing(changes.visit) { id in
            XCTAssertNil(id)
            return self.changes.subscribe(nil, host: "desk", current: { self.allowed }) { try await self.fetch($0) }
        }
        queue.append(try self.page(8))
        let first = Task { await list.watch(access) }
        defer { first.cancel() }
        try await wait { queryCount.withLock { $0 } == 1 }
        var joined = false
        let second = Task { joined = true; await list.watch(access) }
        defer { second.cancel() }
        try await wait { joined }
        first.cancel()
        queue.append(try self.page(9, [(9, "resolved", "ntf_one")]))
        try await wait { self.requests == [nil, 8, 9] }
        XCTAssertEqual(queryCount.withLock { $0 }, 1)
        release.withLock { $0 = true }
        try await wait { queryCount.withLock { $0 } == 2 && list[row: Data("build".utf8)].isEmpty }
        XCTAssertEqual(cancelled, 0)
        second.cancel()
        try await wait { self.cancelled == 1 }
    }
}
