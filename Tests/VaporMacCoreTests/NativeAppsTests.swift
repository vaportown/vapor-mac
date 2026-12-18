// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class NativeAppsTests: XCTestCase {
    // spec[verify app.native.local+3] spec[verify ui.navigation.compact-detail]
    func testAppsDoNotShowMacSetupWhenThereIsNoHost() {
        XCTAssertFalse(CompanionTab.apps.showsSessionList(wide: true, hasHosts: false))
        XCTAssertFalse(CompanionTab.apps.showsSessionList(wide: false, hasHosts: true))
        XCTAssertTrue(CompanionTab.apps.showsSessionList(wide: true, hasHosts: true))
        XCTAssertTrue(CompanionTab.tasks.showsSessionList(wide: false, hasHosts: false))
        XCTAssertTrue(CompanionTab.forum.showsSessionList(wide: true, hasHosts: false))
    }

    func testRendersAndTestProcessesNeverSelectThePersonalLibrary() {
        let home = URL(fileURLWithPath: "/fixture", isDirectory: true)
        func resolve(arguments: [String] = [], environment: [String: String] = [:]) -> URL? {
            NativeAppsClient.personalDirectory(home: home, arguments: arguments, environment: environment)
        }
        XCTAssertEqual(resolve()?.path, "/fixture/.local/share/vapor/apps")
        XCTAssertNil(resolve(arguments: ["/fixture/bin/xctest", "VaporAppTests.xctest"]))
        for flag in SessionMarksFile.renderArguments { XCTAssertNil(resolve(arguments: [flag])) }
        for key in ["VAPOR_MAC_STATE_PATH", "VAPOR_MAC_MENU_BAR_JOURNEY", "VAPOR_MAC_SPEECH_SERVICE_JOURNEY",
                    "VAPOR_MAC_MAIN_WINDOW_SHOT", "VAPOR_MAC_MAIN_WINDOW_SCRIPT", "XCTestConfigurationFilePath",
                    "XCTestBundlePath", "VAPOR_SESSION_ID", "VAPOR_SESSION_TOKEN", "VAPOR_ACCOUNT_ID", "VAPOR_TASK_ID",
                    "VAPOR_SESSION_CREDENTIAL", "VAPOR_SESSION_LINK_CREDENTIAL"] {
            XCTAssertNil(resolve(environment: [key: "/fixture/preview"]))
        }
        XCTAssertEqual(resolve(environment: ["VAPOR_MAC_MAIN_WINDOW": "1"]), resolve())
        XCTAssertEqual(resolve(environment: ["VAPOR_MAC_MARKS_PATH": "/fixture/other"]), resolve())
    }

    private func object(_ value: NativeAppsCommand) throws -> [String: Any] {
        let bytes = try JSONEncoder().encode(value)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    }

    func testRequestsUseOnlyTheSelectedFieldsAndCarryTheOriginalBytes() throws {
        let original = #"{"z":"\\","a":"\u0308"}"#
        let preview = try object(.previewOpen(file: original))
        XCTAssertEqual(preview["file"] as? String, original)
        XCTAssertEqual(preview["action"] as? String, "preview_open")
        let add = try object(.open(file: original, selection: nil))
        XCTAssertNil(add["selection"])
        let share = try object(.previewShare(app: "local", selection: [.itemLabel, .fields]))
        XCTAssertEqual(share["action"] as? String, "preview_share")
        XCTAssertEqual(share["selection"] as? [String], ["itemLabel", "fields"])
        XCTAssertEqual(Set(share.keys), ["action", "app", "selection"])
        XCTAssertEqual(try object(.list).count, 1)
    }

    func testOnlyTheSelectedRegularFileIsReadAndTheBytesAreBounded() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("book.vapor-app.json")
        for rejected in [Data(), Data([0xff]), Data(repeating: 65, count: 8193)] {
            try rejected.write(to: file)
            XCTAssertThrowsError(try NativeAppsClient.read(file))
        }
        let bytes = Data(repeating: 65, count: 8192)
        try bytes.write(to: file)
        XCTAssertEqual(Data(try NativeAppsClient.read(file).utf8), bytes)
        let link = folder.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try NativeAppsClient.read(link))
        XCTAssertThrowsError(try NativeAppsClient.read(folder))
        XCTAssertThrowsError(try NativeAppsClient.read(XCTUnwrap(URL(string: "https://example.org/data.json"))))
    }

    func testEditedLabelsAndGroupedValuesUseTheVisibleFields() throws {
        let data = Data(#"""
        {
          "revision": 23,
          "focus": "here",
          "apps": [{
            "id": "here", "mine": false, "history": [],
            "base": {"format":"vapor-app-v1","id":"book","version":1,"name":"Books","itemLabel":"Book","query":"items.list","layout":"list","fields":["note","tag"]},
            "view": {"format":"vapor-app-v1","id":"book","version":1,"name":"Library","itemLabel":"Book","query":"items.list","layout":"tag","fields":["date","author"]},
            "items": [
              {"id":"one","favorite":false,"values":{"title":"North","note":"Hidden","url":"","date":"","tag":"Coast"}},
              {"id":"two","favorite":true,"values":{"title":"South","note":"","url":"","date":"","tag":"Coast"}},
              {"id":"three","favorite":false,"values":{"title":"West","note":"","url":"","date":"","tag":""}}
            ]
          }]
        }
        """#.utf8)
        let snapshot = try JSONDecoder().decode(NativeAppsSnapshot.self, from: data)
        let app = try XCTUnwrap(snapshot.app(snapshot.focus))
        XCTAssertEqual(app.edits, [.name, .layout, .fields])
        XCTAssertEqual(app.view.inputs, [.date, .tag])
        XCTAssertEqual(app.groups(matching: "").map(\.title), ["No tag", "Coast"])
        XCTAssertEqual(app.groups(matching: "coast").flatMap(\.items).map(\.id), ["two", "one"])
        XCTAssertTrue(app.groups(matching: "hidden").isEmpty)
        let design = try JSONDecoder().decode(NativeAppDesign.self, from: Data(app.view.source.utf8))
        XCTAssertEqual(design, app.view)
        XCTAssertFalse(try app.view.source.contains("Hidden"))
        XCTAssertEqual(app.items[0].values[.author], "You")
    }

    func testTypingInAnAppDoesNotDispatchOrOpenASession() {
        let context = MainWindowKeys.Context(pane: .apps, isTyping: true)
        for key in [MainWindowKeys.returnKey, MainWindowKeys.deleteKey, MainWindowKeys.downArrow] {
            XCTAssertNil(MainWindowKeys.intent(keyCode: key, characters: "", command: false, shift: false,
                                               option: false, control: false, context: context))
        }
    }
}
