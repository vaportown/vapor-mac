// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporMacCore

final class WorkspacePageCatalogTests: XCTestCase, @unchecked Sendable {
    func testOfflineCatalogKeepsRenderingOnTheDeviceWhenTheHostRecovers() async throws {
        let id = "notes"
        let local = InstalledWorkspacePage(id: id, title: "My notes", pluginId: "device/notes")
        let other = InstalledWorkspacePage(id: id, title: "Host notes", pluginId: "host/notes")
        let catalog = try await WorkspacePageCatalog.load(host: { throw WorkspacePageError.unavailable },
                                                           device: { [local] })
        XCTAssertEqual(catalog.pages, [local])
        let content = try await catalog.render(local, host: { _ in .badgePill(text: other.title) },
                                               device: { _ in .badgePill(text: local.title) })
        XCTAssertEqual(content, .badgePill(text: local.title))
        do {
            _ = try await catalog.render(other, host: { _ in .defaultSlot }, device: { _ in .defaultSlot })
            XCTFail("A different publisher's same-named page was accepted")
        } catch WorkspacePageError.unavailable { }
    }

    func testLoopbackSelectionPreservesItsOriginOnFailure() async throws {
        let page = InstalledWorkspacePage(id: "notes", title: "Host notes", pluginId: "host/notes")
        let catalog = try await WorkspacePageCatalog.load(host: { [page] }, device: { [.forum] })
        XCTAssertEqual(catalog.origin, .loopback)
        do {
            _ = try await catalog.render(page, host: { _ in throw WorkspacePageError.unavailable }, device: { _ in .defaultSlot })
            XCTFail("A lost loopback page should offer retry")
        } catch WorkspacePageError.unavailable { }
    }

    func testRequestsBindTheSelectedHostAndTheCatalogPublisher() throws {
        let client = VaporClient(mode: .cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: "fixture"))
        let page = InstalledWorkspacePage(id: "notes", title: "My notes", pluginId: "example/notes")
        XCTAssertThrowsError(try client.buildWorkspacePageRequest(page))
        let request = try client.buildWorkspacePageRequest(page, hostId: "studio")
        let url = try XCTUnwrap(request.url)
        XCTAssertTrue(url.path.hasSuffix("/v1/ui/pages/notes"))
        let query = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertTrue(query.contains(URLQueryItem(name: "plugin_id", value: "example/notes")))
        XCTAssertTrue(query.contains(URLQueryItem(name: "host_id", value: "studio")))
    }

    func testPageIdentifiersAreSafeSinglePathComponents() {
        for id in ["", "..", ".", "nested/path", "a%2Fb", "a?b", "two words"] {
            XCTAssertFalse(InstalledWorkspacePage.validID(id))
        }
        XCTAssertTrue(InstalledWorkspacePage.validID("build-status.2"))
    }
}
