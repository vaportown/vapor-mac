// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import os
import SwiftUI
import VaporMacCore
import XCTest
@testable import VaporUI

private final class WakePageProtocol: URLProtocol, @unchecked Sendable {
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
        case "/v1/ui/pages" where first:
            #"[{"id":"forum","title":"Forum","plugin_id":"@vapor/forum"}]"#
        case "/v1/ui/pages":
            #"[{"id":"forum","title":"Forum","plugin_id":"@vapor/forum"},{"id":"notes","title":"Notes","plugin_id":"example/notes"}]"#
        default:
            #"{"kind":"badge_pill","label":"Notes"}"#
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
final class WorkspacePageWakeTests: XCTestCase {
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
}
