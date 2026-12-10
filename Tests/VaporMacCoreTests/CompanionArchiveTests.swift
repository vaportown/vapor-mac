// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if canImport(CryptoKit)
import Foundation
import XCTest
@testable import VaporMacCore

private final class ArchiveWire: URLProtocol, @unchecked Sendable {
    static let delayedFeatures = AsyncStream<@Sendable () -> Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url,
              let host = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "host_id" })?.value else {
            XCTFail("Every request must target one host")
            client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return
        }
        let json: [String: Any]
        if request.httpMethod == "GET", url.path.hasSuffix("/v2/meta") {
            json = ["host": host == "wrong" ? "elsewhere" : host,
                    "features": host == "older" ? [] : [["name": "confirmed-session-archive"]]]
        } else if request.httpMethod == "POST", host == "studio", url.path.hasSuffix("/v1/tasks/session-a/archive") {
            let body: Data?
            if let direct = request.httpBody { body = direct }
            else if let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }
                var bytes = [UInt8](repeating: 0, count: 2048)
                let n = stream.read(&bytes, maxLength: bytes.count)
                body = n > 0 ? Data(bytes.prefix(n)) : nil
            } else { body = nil }
            let fields = body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            XCTAssertEqual(fields?["host_id"] as? String, host)
            XCTAssertEqual(fields?["rex_block"] as? String, "pane-A")
            XCTAssertNil(fields?["prompt"])
            if fields?["action"] as? String == "stop" { json = ["outcome":"stop_requested"] }
            else { XCTAssertEqual(fields?["action"] as? String, "archive"); json = ["outcome":"closed"] }
        } else {
            XCTFail("Unexpected request to the synthetic host")
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL)); return
        }
        let data = try! JSONSerialization.data(withJSONObject: json)
        if host == "deferred", request.httpMethod == "GET" {
            Self.delayedFeatures.continuation.yield { [self] in respond(data, url: url) }
            return
        }
        respond(data, url: url)
    }
    private func respond(_ data: Data, url: URL) {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor
private final class PhoneArchiveSurface: CompanionArchiveSurface {
    let transport: URLSession
    var client: VaporClient
    var state: PoolState
    var inspectedTaskIdentity: String?
    var canReadArchive = true
    var canControlArchive = true
    func refreshAll() {}

    static func record(_ host: String, state: TaskState, block: String = "pane-A", updated: UInt64 = 1236) -> TaskRecord {
        TaskRecord(id: "session-a", prompt: "fixture prompt", title: "Fixture title", provider: .claude,
                   cwd: "/w", project: "test", rexSession: "test", rexBlock: block, state: state, headline: "",
                   createdAtSecs: 1234, updatedAtSecs: updated, hostId: host)
    }

    init(host: String = "studio") {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ArchiveWire.self]
        transport = URLSession(configuration: configuration)
        client = VaporClient(mode: .cloudRelay(baseURL: URL(string: "https://fixture.invalid")!, token: "synthetic"), session: transport,
                             useNativeTransport: false)
        let row = Self.record(host, state: .working)
        state = PoolState(connection: .connected(hasInitialSnapshot: true), tasks: [row],
                          hosts: [.init(hostId: host, name: "Test Mac", online: true, lastSeenSecs: 1236, projectCount: 1, activeTasks: 1)])
        inspectedTaskIdentity = row.hostIdentity
    }
}

@MainActor
final class CompanionArchiveTests: XCTestCase {
    func testStopArchiveRestartRestoreAndDamagedFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let surface = PhoneArchiveSurface()
        defer { surface.transport.invalidateAndCancel() }
        let storage = CompanionSessionArchive(directory: root)
        let model = CompanionArchiveController(storage: storage)
        let mode = surface.client.mode
        await model.load(surface)
        let running = surface.state.tasks[0]
        await model.perform(running, action: .archive, in: surface, mode: mode)
        let offer = try XCTUnwrap(model.stop)
        await model.perform(offer.task, action: .stop, in: surface, mode: offer.mode)
        XCTAssertTrue(model.entries(in: surface).isEmpty)
        XCTAssertEqual(surface.inspectedTaskIdentity, running.hostIdentity)
        XCTAssertEqual(model.message, "Stop requested. Archive the session after it stops.")
        model.stop = nil
        surface.state.tasks[0] = PhoneArchiveSurface.record("studio", state: .idle)
        let ready = surface.state.tasks[0]
        await model.perform(ready, action: .archive, in: surface, mode: mode)
        let entry = try XCTUnwrap(model.entries(in: surface)[ready.hostIdentity], model.message ?? "Missing archive")
        XCTAssertNil(surface.inspectedTaskIdentity)
        let other = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://fixture.invalid")!, token: "another-synthetic-pairing")
        let otherEntries = try await storage.entries(other)
        XCTAssertTrue(otherEntries.isEmpty)
        let restarted = CompanionArchiveController(storage: CompanionSessionArchive(directory: root))
        await restarted.load(surface)
        XCTAssertEqual(restarted.entries(in: surface)[entry.id], entry)
        await restarted.restore(entry, in: surface)
        XCTAssertTrue(restarted.entries(in: surface).isEmpty)
        let files = try FileManager.default.subpathsOfDirectory(atPath: root.path)
        let file = try XCTUnwrap(files.first(where: { $0.contains("/") }))
        let broken = Data("synthetic damaged archive".utf8)
        try broken.write(to: root.appendingPathComponent(file))
        surface.inspectedTaskIdentity = ready.hostIdentity
        await restarted.perform(ready, action: .archive, in: surface, mode: mode)
        XCTAssertNotNil(restarted.message)
        XCTAssertEqual(surface.inspectedTaskIdentity, ready.hostIdentity)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(file)), broken)
        _ = try await storage.update(entry, archived: true, mode: other)
        try await storage.eraseLocalData(for: mode)
        try await storage.eraseLocalData(for: mode)
        let deleted = try await storage.entries(mode)
        let stillPaired = try await storage.entries(other)
        XCTAssertTrue(deleted.isEmpty)
        XCTAssertEqual(stillPaired[entry.id], entry)
    }

    func testNewTurnAndSameModeReloadCancelStopBeforeSending() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let surface = PhoneArchiveSurface(host: "deferred")
        defer { surface.transport.invalidateAndCancel() }
        let controller = CompanionArchiveController(storage: CompanionSessionArchive(directory: root))
        await controller.load(surface)
        var replies = ArchiveWire.delayedFeatures.stream.makeAsyncIterator()
        for newTurn in [true, false] {
            let selected = surface.state.tasks[0]
            let request = Task { await controller.perform(selected, action: .stop, in: surface, mode: surface.client.mode) }
            let response = await replies.next()
            if newTurn {
                surface.state.tasks[0] = PhoneArchiveSurface.record("deferred", state: .working, updated: selected.updatedAtSecs + 1)
            } else {
                await controller.load(surface)
            }
            try XCTUnwrap(response)()
            await request.value
            XCTAssertTrue(controller.entries(in: surface).isEmpty)
            XCTAssertNil(controller.message)
            XCTAssertEqual(surface.inspectedTaskIdentity, selected.hostIdentity)
        }
    }

    func testSuccessorPaneIsVisibleAndNewWorkRestoresTheArchivedSession() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let surface = PhoneArchiveSurface()
        defer { surface.transport.invalidateAndCancel() }
        let storage = CompanionSessionArchive(directory: root)
        let selected = PhoneArchiveSurface.record("studio", state: .idle)
        let entry = try XCTUnwrap(CompanionArchivedSession(task: selected))
        _ = try await storage.update(entry, archived: true, mode: surface.client.mode)
        let controller = CompanionArchiveController(storage: storage)
        await controller.load(surface)
        XCTAssertTrue(entry.matches(selected))
        XCTAssertFalse(entry.matches(PhoneArchiveSurface.record("studio", state: .idle, block: "new-pane")))
        let resumed = PhoneArchiveSurface.record("studio", state: .working, updated: selected.updatedAtSecs + 10)
        surface.state.tasks = [resumed]
        XCTAssertFalse(entry.matches(resumed))
        await controller.reconcile(in: surface)
        let retained = try await storage.entries(surface.client.mode)
        XCTAssertTrue(retained.isEmpty)
    }

    func testMissingCapabilityWrongHostAndReboundPaneCannotArchiveOrCloseDetail() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for host in ["older", "wrong"] {
            let surface = PhoneArchiveSurface(host: host)
            defer { surface.transport.invalidateAndCancel() }
            let model = CompanionArchiveController(storage: CompanionSessionArchive(directory: root))
            await model.load(surface)
            surface.state.tasks[0] = PhoneArchiveSurface.record(host, state: .idle)
            let original = surface.state.tasks[0]
            await model.perform(original, action: .archive, in: surface, mode: surface.client.mode)
            XCTAssertEqual(model.message, "Update the Vapor daemon on this Mac so it can confirm the archive.")
            XCTAssertEqual(surface.inspectedTaskIdentity, original.hostIdentity)
            surface.state.tasks[0] = PhoneArchiveSurface.record(host, state: .idle, block: "replacement")
            model.message = nil
            await model.perform(original, action: .stop, in: surface, mode: surface.client.mode)
            XCTAssertTrue(model.entries(in: surface).isEmpty)
            XCTAssertNil(model.message)
        }
    }
}
#endif
