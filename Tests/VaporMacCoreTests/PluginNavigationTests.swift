// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class PluginNavigationTests: XCTestCase {
    func testDeviceApprovedWebSurfaceAcceptsBoundedContentAndRejectsInvalidWire() {
        func render(html: String, title: String = "Notes", height: Int = 240, id: String = "example/notes") -> VaporViewNode? {
            VaporAppCoreBridge.nativeSlot(.object(["kind": .string("isolated_web_surface"), "plugin_id": .string(id),
                "title": .string(title), "html": .string(html), "height_pt": .int(Int64(height))]), task: nil)
        }
        let html = String(repeating: "a", count: 32_768)
        XCTAssertEqual(render(html: html), .isolatedWebSurface(pluginId: "example/notes", title: "Notes", html: html, heightPt: 240))
        XCTAssertNil(render(html: html + "a"))
        XCTAssertNil(render(html: "", title: String(repeating: "é", count: 81)))
        XCTAssertNil(render(html: "", height: 601))
        XCTAssertNil(render(html: "", id: ""))
    }

    func testOnlyExactCurrentMainDocumentCanNavigate() throws {
        let source = try XCTUnwrap(URL(string: "vapor-plugin://p-current/approved.html"))
        func permits(_ target: URL?, _ method: String = "GET", _ main: Bool = true) -> Bool {
            VaporPluginNavigation.permits(document: source, target: target, method: method, mainFrame: main)
        }
        XCTAssertTrue(permits(source))
        XCTAssertFalse(permits(source, "POST"))
        XCTAssertFalse(permits(source, "GET", false))
        XCTAssertFalse(permits(nil))
        for address in ["https://example.test/", "vapor-plugin://p-other/approved.html",
                        "vapor-plugin://p-current/old.html", "file:///tmp/preview.html"] {
            XCTAssertFalse(permits(URL(string: address)))
        }
    }
}
