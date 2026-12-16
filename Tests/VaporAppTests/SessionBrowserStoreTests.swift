// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
import VaporMacCore
@testable import VaporApp

private final class SessionBrowserFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, url.path == "/rpc", url.host == "127.0.0.1",
              request.httpMethod == "POST", request.value(forHTTPHeaderField: "Cache-Control") == "no-store",
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let body = #"""
        {"ok":true,"data":[
          {"tabId":"example","link":{"sessionId":"wrapper","taskId":"task"},"origin":"https://example.org","profile":"work","documentId":"2490933B-92E2-4970-8F90-D88A6A48740D","canPick":true,"canPreview":true},
          {"tabId":"terminal","link":{"sessionId":"wrapper"},"origin":"https://example.org","profile":"work","documentId":"782086EA-C8AE-4D77-9F62-31AA5D859B9A","canPick":true,"canPreview":true},
          {"tabId":"other","link":{"sessionId":"other","taskId":"task"},"origin":"https://example.org","profile":"work","documentId":"A2A6A51B-660A-4368-BF49-5AA3F6A3F3BE","canPick":true,"canPreview":true},
          {"tabId":"bad","link":{"sessionId":"wrapper"},"origin":"https://example.org?q=private","profile":"work","documentId":"5E8C7B99-1787-4C95-B111-FC5625552305","canPick":true,"canPreview":true}
        ]}
        """#
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class BrowserStartupFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, url.path == "/health", request.httpMethod == "GET",
              let version = request.value(forHTTPHeaderField: "Fixture-Version"),
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            XCTFail("Opening a session tab should not list unrelated tabs or profiles.")
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"status":"ok","version":"\#(version)"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
final class SessionBrowserStoreTests: XCTestCase {
    private func row(_ wrapper: String? = "wrapper", provider: ProviderKind = .codex,
                     host: String? = "desk", terminal: Bool = false, id: String = "task",
                     pid: UInt32? = 42) -> TaskRecord {
        .init(id: id, prompt: "", title: "Review", provider: provider, cwd: "", project: "", rexSession: "",
              sessionId: wrapper, pid: pid, state: .working, headline: "", createdAtSecs: 12, updatedAtSecs: 12,
              hostId: host, origin: terminal ? .terminal : nil)
    }

    private func host(_ id: String = "desk", online: Bool = true) -> HostSummary {
        .init(hostId: id, name: id, online: online, lastSeenSecs: 18, projectCount: 1, activeTasks: 1)
    }

    private func makeStore(browser: String = "http://127.0.0.1:7846", executable: String? = nil,
                           version: String? = nil) throws -> PoolStore {
        let config = URLSessionConfiguration.ephemeral
        if let version {
            config.protocolClasses = [BrowserStartupFixture.self]
            config.httpAdditionalHeaders = ["Fixture-Version": version]
        } else {
            config.protocolClasses = [SessionBrowserFixture.self]
        }
        let session = URLSession(configuration: config)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock {
            session.invalidateAndCancel()
            try FileManager.default.removeItem(at: root)
        }
        let store = PoolStore(session: session, environment: [
            "VAPOR_DAEMON_URL": "http://127.0.0.1:1", "VAPOR_BROWSER_URL": browser,
            "VAPOR_MAC_LOG_PATH": root.appendingPathComponent("log").path,
            "VAPOR_MAC_STATE_PATH": root.appendingPathComponent("state").path
        ], findBrowserExecutable: { executable }, connectionModeOverride: .local(.defaultLocal), locateRex: { nil })
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.daemonFeatures = .init(version: "fixture", features: [], host: "desk")
        store.state.tasks = [row()]
        store.sessionsLoaded = true
        PoolReducer.setHosts(state: &store.state, hosts: [host()])
        return store
    }

    func testOpeningASessionChecksOnlyBrowserHealthAndExplainsAnOlderRelease() async throws {
        for version in ["0.9.10", "0.10.0", "1.0.0"] {
            let pool = try makeStore(version: version)
            do {
                try await pool.prepareSessionBrowser()
                XCTAssertNotEqual(version, "0.9.10")
            } catch {
                XCTAssertEqual(version, "0.9.10")
                XCTAssertTrue(error.localizedDescription.contains("Update Vapor Browser"))
            }
        }
    }

    func testInitialBrowserAvailabilityUsesTheSameDiscoveryAsOpen() throws {
        XCTAssertNil(try makeStore().localBrowserPath)
        XCTAssertEqual(try makeStore(executable: "/fixture/browser").localBrowserPath, "/fixture/browser")
    }

    func testAmbiguousWrapperCannotMatchASecondSessionDuringRefresh() async throws {
        let pool = try makeStore(), browser = pool.sessionBrowser
        let loaded = await browser.refresh()
        XCTAssertTrue(loaded)
        let duplicate = row(terminal: true, id: "imported")
        pool.state.tasks.append(duplicate)
        XCTAssertNil(browser.link(for: duplicate))
        XCTAssertTrue(browser.tabs(for: duplicate).isEmpty)
        XCTAssertEqual(browser.tabs(for: row()).map(\.tabId), ["example"])
        let refreshed = await browser.refresh()
        XCTAssertTrue(refreshed)
        XCTAssertEqual(browser.tabs.map(\.tabId), ["example"])
        pool.state.tasks = [row()]
        let recovered = await browser.refresh()
        XCTAssertTrue(recovered)
        XCTAssertEqual(browser.tabs(for: row()).map(\.tabId), ["example", "terminal"])
    }

    func testRotationRetainsTheLiveTabButReplacingItsWrapperDropsIt() async throws {
        let pool = try makeStore(), browser = pool.sessionBrowser
        let loaded = await browser.refresh()
        XCTAssertTrue(loaded)
        XCTAssertEqual(browser.tabs.map(\.tabId), ["example", "terminal"])
        let original = try XCTUnwrap(browser.tabs(for: row()).first)
        pool.state.tasks = [row(provider: .claude)]
        XCTAssertEqual(browser.tabs(for: row(provider: .claude)).first, original)
        pool.state.tasks = [row("replacement")]
        XCTAssertTrue(browser.tabs(for: row("replacement")).isEmpty)
        XCTAssertTrue(browser.tabs(for: row()).isEmpty)
        do {
            _ = try await browser.perform("focus", on: original)
            XCTFail("A retired tab reached Browser.")
        } catch SessionBrowserStore.Failure.changed {}
        pool.connectionModeOverride = nil
        XCTAssertTrue(browser.tabs.isEmpty)
    }

    func testOnlyLocallyRegisteredWrappersCanOpenTabsAndTheSameWrapperCanResume() async throws {
        let pool = try makeStore(), browser = pool.sessionBrowser
        let opened = await browser.refresh()
        XCTAssertTrue(opened)
        let original = try XCTUnwrap(browser.tabs(for: row()).first)
        // A registration from another host can carry the local host's row ID
        // and wrapper ID. The service has no local PID to watch for it.
        for unavailable in [row(pid: nil), row(pid: 0), row(host: nil)] {
            pool.state.tasks = [unavailable]
            XCTAssertNil(browser.link(for: unavailable))
            XCTAssertTrue(browser.tabs(for: unavailable).isEmpty)
            do {
                _ = try await browser.perform("focus", on: original)
                XCTFail("A missing local registration reached Browser.")
            } catch SessionBrowserStore.Failure.changed {}
        }
        // A switch drops the PID until the wrapper reports the next provider.
        pool.state.tasks = [row(pid: nil)]
        let paused = await browser.refresh()
        XCTAssertTrue(paused)
        XCTAssertTrue(browser.tabs.isEmpty)
        pool.state.tasks = [row(provider: .claude)]
        let resumed = await browser.refresh()
        XCTAssertTrue(resumed)
        XCTAssertEqual(browser.tabs(for: row(provider: .claude)).first, original)
    }

    func testAnUnconfirmedHostOrRemoteBrowserCannotAcquireTheLink() async throws {
        let pool = try makeStore(), browser = pool.sessionBrowser
        XCTAssertNotNil(browser.link(for: row()))
        for hosts in [[], [host(online: false)], [host(), host("other")], [host("other")]] {
            PoolReducer.setHosts(state: &pool.state, hosts: hosts)
            XCTAssertNil(browser.link(for: row()))
        }
        PoolReducer.setHosts(state: &pool.state, hosts: [host()])
        for task in [row(nil), row(""), row(host: "other")] {
            pool.state.tasks = [task]
            XCTAssertNil(browser.link(for: task))
        }
        let terminal = row(terminal: true)
        pool.state.tasks = [terminal]
        XCTAssertEqual(browser.link(for: terminal), BrowserSessionLink(sessionId: "wrapper"))
        let remote = try makeStore(browser: "https://example.org")
        XCTAssertNil(remote.sessionBrowser.link(for: row()))
    }
}
