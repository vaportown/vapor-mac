// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class WorkspacePageLinkTests: XCTestCase {
    private func parse(_ raw: String) -> WorkspacePageLink? { URL(string: raw).flatMap(WorkspacePageLink.init) }

    func testOnlyFixedWorkspacePathAndIdentifiersAreAccepted() throws {
        let base = "vapor://workspace/page"
        let query = "?id=notes&plugin_id=example%2Fnotes"
        let link = try XCTUnwrap(parse(base + query))
        XCTAssertEqual(link.pageID, "notes")
        XCTAssertEqual(link.pluginID, "example/notes")
        XCTAssertNil(link.hostID)
        XCTAssertEqual(parse(base + "?id=notes&plugin_id=example%2Freport%2Bbeta%26notes")?.pluginID, "example/report+beta&notes")
        XCTAssertNil(parse(base + "?id=notes&plugin_id=one&plugin_id=two"))
        XCTAssertNil(parse(base + "?id=notes&plugin_id=example%0Aother"))
        XCTAssertNil(parse(base + "?id=notes&plugin_id=" + String(repeating: "a", count: 129)))
        for invalid in [
            base + query + "&id=other", base + query + "&host_id=", base + query + "&html=private", base + query + "#hidden",
            base + "?id=..&plugin_id=demo", base + "?id=a%2Fb&plugin_id=demo", base + "?id=notes",
            "https://workspace/page" + query, "vapor://user@workspace/page" + query,
            "vapor://workspace:8080/page" + query, "vapor://elsewhere/page" + query, "vapor://workspace/%70age" + query
        ] { XCTAssertNil(parse(invalid), invalid) }
    }

    func testPairedLinksRequireAKnownHostOnTheCurrentAccount() throws {
        let local = try XCTUnwrap(parse("vapor://workspace/page?id=notes&plugin_id=example/notes"))
        let paired = try XCTUnwrap(parse("vapor://workspace/page?id=notes&plugin_id=example/notes&host_id=studio"))
        let mode = RelayConnectionMode.cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: "fixture")
        let suite = [HostSummary(hostId: "studio", name: "Studio", online: false, lastSeenSecs: 0, projectCount: 0, activeTasks: 0)]
        XCTAssertTrue(local.permits(.local(.defaultLocal), knownHosts: []))
        XCTAssertFalse(local.permits(mode, knownHosts: suite))
        XCTAssertFalse(paired.permits(.local(.defaultLocal), knownHosts: suite))
        XCTAssertTrue(paired.permits(mode, knownHosts: suite))
        XCTAssertFalse(paired.permits(mode, knownHosts: []))
        XCTAssertFalse(paired.permits(.cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: ""), knownHosts: suite))
        XCTAssertNil(paired.resolve(in: .bundled))
    }
}
