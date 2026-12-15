// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import os
import SwiftUI
import XCTest
@testable import VaporMacCore
@testable import VaporApp
@testable import VaporUI

private final class WakePageProtocol: URLProtocol, @unchecked Sendable {
    @MainActor static var beforeCatalog: (() -> Void)?
    static let paths = OSAllocatedUnfairLock(initialState: [String]())
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url else { return }
        let first = Self.paths.withLock { paths in
            paths.append(url.path)
            return paths.count == 1
        }
        let body = switch url.path {
        case let path where path.hasSuffix("/v1/hosts"):
            #"[{"host_id":"mac","name":"Studio","online":true,"last_seen_secs":1,"project_count":1,"active_tasks":0}]"#
        case "/v1/ui/pages" where first:
            #"[{"id":"forum","title":"Forum","plugin_id":"@vapor/forum"}]"#
        case "/v1/ui/pages":
            #"[{"id":"forum","title":"Forum","plugin_id":"@vapor/forum"},{"id":"notes","title":"Notes","plugin_id":"example/notes"}]"#
        default:
            #"{"kind":"badge_pill","label":"Notes"}"#
        }
        if url.path == "/v1/ui/pages" {
            let delivery = Catalog(request: self, url: url, body: body)
            Task { @MainActor in delivery.send() }
        } else { reply(url, body) }
    }

    private struct Catalog: @unchecked Sendable {
        let request: WakePageProtocol
        let url: URL
        let body: String

        @MainActor func send() {
            WakePageProtocol.beforeCatalog?()
            request.reply(url, body)
        }
    }

    private func reply(_ url: URL, _ body: String) {
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
final class WorkspacePageWakeTests: XCTestCase {
    private func pinnedLink(_ id: String) throws -> WorkspacePageLink {
        let url = try XCTUnwrap(URL(string: "vapor://workspace/page?id=notes&plugin_id=example%2Fnotes&host_id=\(id)"))
        return try XCTUnwrap(WorkspacePageLink(url))
    }

    func testPageBeforeTheFirstHostListCannotCrossAccountsOrAChangeOfMac() throws {
        let relay = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://example.invalid")!, token: "fixture")
        for mode in [RelayConnectionMode.local(.defaultLocal), relay] {
            let store = PoolStore(environment: ["VAPOR_DAEMON_URL": "http://127.0.0.1:1", "VAPOR_MAC_LOG_PATH": "/dev/null"],
                                  allowConnections: false, connectionModeOverride: mode, locateRex: { nil })
            let model = MainWindowModel(defaults: nil)
            let page = WorkspacePageHandoff(link: try pinnedLink("mac"), mode: mode)
            model.request(.page(page), store: store)
            XCTAssertEqual(store.currentForumConnection.hostId, "mac")
            XCTAssertFalse(store.canRefreshForum)
            XCTAssertEqual(store.workspacePageHandoff, page)
            if mode.isCloudRelay {
                store.selectHost("other")
                XCTAssertNil(store.workspacePageHandoff)
                model.request(.page(page), store: store)
                XCTAssertEqual(store.workspacePageHandoff, page)
            }
            store.connectionModeOverride = mode.isCloudRelay ? .local(.defaultLocal) : relay
            XCTAssertNil(store.workspacePageHandoff)
            model.request(.page(page), store: store)
            XCTAssertNil(store.workspacePageHandoff)
        }
    }

    func testPinnedPageWaitsForTheConfirmedMacWithoutReplacingItsInterruptedEditor() async throws {
        let relay = RelayConnectionMode.cloudRelay(baseURL: URL(string: "https://example.invalid")!, token: "fixture")
        for mode in [RelayConnectionMode.local(.defaultLocal), relay] {
            for returningMac in ["mac", "other"] {
                WakePageProtocol.paths.withLock { $0 = [] }
                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [WakePageProtocol.self]
                let session = URLSession(configuration: configuration)
                defer { session.invalidateAndCancel() }
                let store = PoolStore(session: session, environment: ["VAPOR_DAEMON_URL": "http://127.0.0.1:1",
                                      "VAPOR_MAC_LOG_PATH": "/dev/null"], allowConnections: false,
                                      connectionModeOverride: mode, locateRex: { nil })
                func host(_ id: String) -> HostSummary {
                    HostSummary(hostId: id, name: "Studio", online: true, lastSeenSecs: 1, projectCount: 1, activeTasks: 0)
                }
                store.start()
                store.state.connection = .connected(hasInitialSnapshot: true)
                store.state.hosts = [host("mac")]
                let model = MainWindowModel(defaults: nil)
                model.showForum()
                store.selectedForumThreadId = "draft"
                let editor = store.currentForumConnection
                store.retryTransport()
                XCTAssertEqual(store.currentForumConnection, editor)

                let wrong = await store.client.canOpenWorkspaceLink(try pinnedLink("other"), knownHosts: store.state.hosts)
                XCTAssertFalse(wrong)
                let page = WorkspacePageHandoff(link: try pinnedLink("mac"), mode: mode)
                let permitted = await store.client.canOpenWorkspaceLink(page.link, knownHosts: store.state.hosts)
                XCTAssertTrue(permitted)
                model.request(.page(page), store: store)
                store.state.awaitingHosts = true
                store.state.connection = .connected(hasInitialSnapshot: true)
                XCTAssertEqual(store.workspacePageHandoff, page)
                XCTAssertEqual(store.currentForumConnection, editor)
                XCTAssertEqual(store.selectedForumThreadId, "draft")
                XCTAssertFalse(store.canRefreshForum)
                XCTAssertEqual(store.state.selectedHostId, mode.isCloudRelay ? "mac" : nil)

                PoolReducer.setHosts(state: &store.state, hosts: [host(returningMac)])
                if returningMac == "other" {
                    XCTAssertNil(store.workspacePageHandoff)
                    XCTAssertNotEqual(store.currentForumConnection, editor)
                    model.request(.page(page), store: store)
                    XCTAssertNil(store.workspacePageHandoff)
                    continue
                }
                XCTAssertEqual(store.currentForumConnection, editor)
                XCTAssertEqual(store.selectedForumThreadId, "draft")
                XCTAssertTrue(store.canRefreshForum)
                XCTAssertEqual(store.workspacePageHandoff, page)
                if mode.isLocalLoopback {
                    try await renderPinnedPage(page, store: store)
                } else {
                    // A relay uses this device's extension catalog, never the remote Mac's.
                    let notes = InstalledWorkspacePage(id: "notes", title: "Notes", pluginId: "example/notes")
                    let catalog = try await WorkspacePageCatalog.load(host: nil, device: { [.forum, notes] })
                    XCTAssertEqual(store.workspacePageHandoff?.link.resolve(in: catalog), notes)
                    XCTAssertEqual(WakePageProtocol.paths.withLock { $0.count }, 2)
                    PoolReducer.markSubscriptionRequired(state: &store.state)
                    XCTAssertNil(store.workspacePageHandoff)
                }
            }
        }
    }

    private func renderPinnedPage(_ page: WorkspacePageHandoff, store: PoolStore) async throws {
        var received = false
        WakePageProtocol.beforeCatalog = {
            received = true
            XCTAssertEqual(store.workspacePageHandoff, page)
        }
        defer { WakePageProtocol.beforeCatalog = nil }
        let pages = VaporWorkspacePages(client: store.client, hostId: store.currentForumConnection.hostId,
                                       handoff: Binding(get: { store.workspacePageHandoff },
                                                        set: { store.workspacePageHandoff = $0 })) { _, _ in Color.clear }
        let view = NSHostingView(rootView: pages)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 370, height: 490),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        let end = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < end {
            view.layoutSubtreeIfNeeded()
            if WakePageProtocol.paths.withLock({ $0.last == "/v1/ui/pages/notes" }) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(received)
        XCTAssertNil(store.workspacePageHandoff)
        XCTAssertEqual(WakePageProtocol.paths.withLock { $0 }, ["/v1/hosts", "/v1/hosts", "/v1/ui/pages", "/v1/ui/pages/notes"])
    }

    func testLinkReceivedWithoutAClientUsesTheNextCatalogOnTheSameMac() async throws {
        WakePageProtocol.paths.withLock { $0 = [] }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WakePageProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = VaporClient(mode: .local(.defaultLocal), session: session)
        var pending: WorkspacePageHandoff?
        var displayed: WorkspacePageCatalog.Origin?
        func pages(_ client: VaporClient?) -> some View {
            VaporWorkspacePages(client: client, hostId: "mac",
                                handoff: Binding(get: { pending }, set: { pending = $0 })) { _, origin in
                Color.clear.onChange(of: origin, initial: true) { _, next in displayed = next }
            }
        }

        let host = NSHostingView(rootView: pages(client))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 370, height: 490),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        func settle(until ready: () -> Bool) async throws {
            let end = ContinuousClock.now + .seconds(2)
            repeat {
                host.layoutSubtreeIfNeeded()
                if ready() { return }
                try await Task.sleep(for: .milliseconds(5))
            } while ContinuousClock.now < end
        }

        try await settle { displayed == .loopback }
        XCTAssertEqual(displayed, .loopback)
        let url = try XCTUnwrap(URL(string: "vapor://workspace/page?id=notes&plugin_id=example%2Fnotes"))
        let link = WorkspacePageHandoff(link: try XCTUnwrap(WorkspacePageLink(url)), mode: client.mode)
        pending = link
        host.rootView = pages(nil)
        try await settle { displayed == .device }
        XCTAssertEqual(displayed, .device)
        XCTAssertEqual(pending, link)

        // The editor survives wake. Notes was installed during the interruption.
        host.rootView = pages(client)
        try await settle { WakePageProtocol.paths.withLock { $0.count >= 3 } }
        XCTAssertNil(pending)
        XCTAssertEqual(WakePageProtocol.paths.withLock { $0 }, ["/v1/ui/pages", "/v1/ui/pages", "/v1/ui/pages/notes"])
    }

    func testForegroundReloadsPageCatalogWithoutManualRefresh() async throws {
        WakePageProtocol.paths.withLock { $0 = [] }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WakePageProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = VaporClient(mode: .local(.defaultLocal), session: session)
        var loaded = false
        func pages(_ scene: ScenePhase) -> some View {
            VaporWorkspacePages(client: client, hostId: "mac", handoff: .constant(nil)) { _, origin in
                Color.clear.onChange(of: origin, initial: true) { _, next in loaded = next == .loopback }
            }
            .environment(\.scenePhase, scene).environment(\.accessibilityEnabled, true)
        }
        let view = NSHostingView(rootView: pages(.inactive))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 310, height: 430),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        let end = ContinuousClock.now + .seconds(3)
        while !loaded && ContinuousClock.now < end {
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(loaded)
        view.rootView = pages(.active)
        while forumUpdateElement("vapor.workspace.pages", in: view) == nil && ContinuousClock.now < end {
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(forumUpdateElement("vapor.workspace.pages", in: view))
        XCTAssertNil(forumUpdateElement("Refresh", in: view))
        XCTAssertEqual(WakePageProtocol.paths.withLock { $0 }, ["/v1/ui/pages", "/v1/ui/pages"])
    }
}
