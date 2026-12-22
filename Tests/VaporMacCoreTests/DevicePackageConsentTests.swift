// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if canImport(VaporCoreBindings)
import CryptoKit
import Foundation
import VaporCoreBindings
import XCTest
@testable import VaporMacCore

final class DevicePackageConsentTests: XCTestCase {
    func testDeviceRowRechecksApprovedSlotsAfterInstallationAndReopen() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        func device(_ id: String) throws -> VaporAppCoreBridge {
            try VaporAppCoreBridge(surface: SurfaceCore.open(deviceId: id, path: dir.appendingPathComponent(id + ".db").path))
        }
        let key = Curve25519.Signing.PrivateKey()
        let publisher = key.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined()
        let permissions = #"{"storage":false,"facets_read":[],"facets_write":[],"ml":[],"network":[],"ui_slots":["session.row.badges"]}"#
        let source = #"export default definePlugin({id:"example/row",slots:{"session.row.badges":{mode:"replace",render(task){return {kind:"badge_pill",label:task.title,accent_hex:'#ffffff'};}}}});"#
        let (raw, package) = try signed(id: "example/row", key: key, publisher: publisher, permissions: permissions, source: source)
        let task = VaporTask(id: "row", prompt: "Review", title: "Reading", provider: .codex, cwd: "/work",
                             project: "app", rexSession: "app", state: .working, headline: "", createdAtSecs: 1, updatedAtSecs: 2)
        let input = VaporAppCoreBridge.SessionSlotInput(task, using: JSONEncoder())
        func row(_ device: VaporAppCoreBridge) throws -> [VaporSlotId: VaporViewNode] {
            try XCTUnwrap(device.evaluateTaskSlots([.sessionRowLeadingVisual, .sessionRowBadges], input: input))
        }
        let mac = try device("mac")
        try mac.stagePackage(raw, package: package)
        XCTAssertTrue(try row(mac).isEmpty)
        try mac.installReviewedLocalPackage(mac.previewLocalPackage(package))
        XCTAssertEqual(try row(mac)[.sessionRowBadges], .badgePill(text: "Reading"))
        XCTAssertEqual(try row(device("mac"))[.sessionRowBadges], .badgePill(text: "Reading"))
        XCTAssertTrue(try row(device("phone")).isEmpty)
    }

    // spec[verify plugin.permission.scopes] spec[verify plugin.region.compose-data]
    func testSignedSessionCardFollowsEachDevicesOwnGrant() throws {
        let key = Curve25519.Signing.PrivateKey()
        let publisher = key.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined()
        let source = #"export default definePlugin({id:"example/reader",slots:{"session.detail.body_cards":{mode:"replace",render(){return {kind:"action_button",id:"session.copy_prompt",label:"Copy request"};}}}});"#
        let permissions = #"{"storage":false,"facets_read":[],"facets_write":[],"ml":[],"network":[],"ui_slots":["session.detail.body_cards"]}"#
        let (bytes, package) = try signed(id: "example/reader", key: key, publisher: publisher, permissions: permissions, source: source)
        let mac = try VaporAppCoreBridge(surface: SurfaceCore.open(deviceId: "mac", path: nil))
        let phone = try VaporAppCoreBridge(surface: SurfaceCore.open(deviceId: "phone", path: nil))
        let task = VaporTask(id: "proof", prompt: "Review", title: "Reading", provider: .codex, cwd: "/work",
                             project: "app", rexSession: "app", state: .working, headline: "", createdAtSecs: 1, updatedAtSecs: 2)
        let input = VaporAppCoreBridge.SessionSlotInput(task, using: JSONEncoder())
        func cards(_ device: VaporAppCoreBridge) throws -> [VaporSlotId: VaporViewNode] {
            try XCTUnwrap(device.evaluateTaskSlots([.sessionDetailBodyCards, .sessionDetailFooter], input: input))
        }
        let expected: [VaporSlotId: VaporViewNode] = [.sessionDetailBodyCards: .actionButton(id: "session.copy_prompt", label: "Copy request")]
        for device in [mac, phone] {
            try device.stagePackage(bytes, package: package)
            XCTAssertTrue(try cards(device).isEmpty)
        }
        let macReview = try mac.previewLocalPackage(package)
        XCTAssertEqual(try macReview.grants().map(\.scope), [VaporSlotId.sessionDetailBodyCards.rawValue])
        XCTAssertThrowsError(try phone.installReviewedLocalPackage(macReview))
        try mac.installReviewedLocalPackage(macReview)
        XCTAssertEqual(try cards(mac), expected)
        XCTAssertTrue(try cards(phone).isEmpty)
        let phoneReview = try phone.previewLocalPackage(package)
        try phone.installReviewedLocalPackage(phoneReview)
        XCTAssertEqual(try cards(phone), expected)

        // The renderer stays identical. Only this device accepts an update dropping the slot.
        let noSlots = #"{"storage":false,"facets_read":[],"facets_write":[],"ml":[],"network":[],"ui_slots":[]}"#
        let (update, revised) = try signed(id: package.id, key: key, publisher: publisher, permissions: noSlots,
                                           source: source, version: "1.1.0")
        try phone.stagePackage(update, package: revised)
        let withdrawal = try phone.previewLocalPackage(revised)
        XCTAssertTrue(try withdrawal.grants().isEmpty)
        XCTAssertEqual(try cards(phone), expected)
        try phone.installReviewedLocalPackage(withdrawal)
        XCTAssertTrue(try cards(phone).isEmpty)
        XCTAssertThrowsError(try phone.installReviewedLocalPackage(phoneReview))
        XCTAssertTrue(try cards(phone).isEmpty)
        XCTAssertEqual(try cards(mac), expected)
    }

    func testPairedDeviceRequiresOwnApprovalAndKeepsItAfterRestart() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        func device(_ id: String) throws -> VaporAppCoreBridge {
            try VaporAppCoreBridge(surface: SurfaceCore.open(deviceId: id, path: dir.appendingPathComponent(id + ".db").path))
        }
        let key = Curve25519.Signing.PrivateKey()
        let publisher = key.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined()
        let permissions = #"{"storage":false,"facets_read":[],"facets_write":[],"ml":[],"network":[],"ui_slots":["workspace.pages"]}"#
        let source = #"export default definePlugin({id:"example/page",pages:{sample:{title:"Sample page",render(state){return {kind:"badge_pill",label:Object.keys(state).sort().join(",")+":"+state.page_id,accent_hex:'#ffffff'};}}}});"#
        let (raw, record) = try signed(id: "example/page", key: key, publisher: publisher, permissions: permissions, source: source)
        let first = try device("mac")
        let phone = try device("phone")
        try first.stagePackage(raw, package: record)
        try phone.stagePackage(raw, package: record)
        XCTAssertEqual(try phone.localSignedPackages(), [record])
        XCTAssertFalse(try phone.installedWorkspacePages().contains { $0.id == "sample" })
        let approved = try first.previewLocalPackage(record)
        XCTAssertEqual(try approved.grants().filter(\.added).map(\.scope), ["workspace.pages"])
        XCTAssertThrowsError(try phone.installReviewedLocalPackage(approved))
        let beforeInstall = try XCTUnwrap(first.reusableSlotRuntime)
        try first.installReviewedLocalPackage(approved)
        XCTAssertNotEqual(first.reusableSlotRuntime, beforeInstall)
        let reopened = try device("mac")
        XCTAssertTrue(try reopened.previewLocalPackage(record).grants().allSatisfy { !$0.added })
        let catalog = try WorkspacePageCatalog(pages: reopened.installedWorkspacePages(), origin: .device)
        let link = try XCTUnwrap(URL(string: "vapor://workspace/page?id=sample&plugin_id=example%2Fpage").flatMap(WorkspacePageLink.init))
        let page = try XCTUnwrap(link.resolve(in: catalog))
        XCTAssertNil(link.resolve(in: try WorkspacePageCatalog(pages: phone.installedWorkspacePages(), origin: .device)))
        XCTAssertEqual(page.title, "Sample page")
        let other = InstalledWorkspacePage(id: page.id, title: page.title, pluginId: "other/notes")
        XCTAssertThrowsError(try reopened.renderWorkspacePage(other))
        XCTAssertThrowsError(try reopened.renderPersonalForum(page, snapshot: ForumSnapshot()))
        XCTAssertEqual(try reopened.renderWorkspacePage(page), .badgePill(text: "page_id:sample"))
        XCTAssertThrowsError(try phone.renderWorkspacePage(page))
        let own = try phone.previewLocalPackage(record)
        XCTAssertTrue(try own.grants().contains { $0.added })
        try phone.installReviewedLocalPackage(own)
    }
    func testReservedPersonalForumReceivesDataOnlyOnItsApprovingDevice() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        func device(_ id: String) throws -> VaporAppCoreBridge {
            try VaporAppCoreBridge(surface: SurfaceCore.open(deviceId: id, path: directory.appendingPathComponent(id + ".db").path))
        }
        let key = Curve25519.Signing.PrivateKey()
        let publisher = key.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined()
        let id = "local/" + publisher + "-forum"
        let source = #"export default definePlugin({id:"@vapor/forum",pages:{forum:{title:"My Forum",render(s){return {kind:"badge_pill",label:s.posts[0].body,accent_hex:'#987654'};}}}});"#
        let permissions = #"{"storage":false,"facets_read":["@vapor/forum"],"facets_write":[],"ml":[],"network":[],"ui_slots":["workspace.pages"]}"#
        let (bytes, record) = try signed(id: id, key: key, publisher: publisher, permissions: permissions, source: source)
        let mac = try device("mac")
        let phone = try device("phone")
        let descriptor = InstalledWorkspacePage(id: "forum", title: "My Forum", pluginId: id)
        let corpus = ForumSnapshot(posts: [.init(id: "p", threadId: "t", project: "a", authorLabel: "Owner", bodyMd: "Private decision", createdAt: 1)])
        for runtime in [mac, phone] { try runtime.stagePackage(bytes, package: record) }
        XCTAssertThrowsError(try mac.renderPersonalForum(descriptor, snapshot: corpus))
        try mac.installReviewedLocalPackage(mac.previewLocalPackage(record))
        let catalog = try WorkspacePageCatalog(pages: mac.installedWorkspacePages(), origin: .device)
        XCTAssertEqual(catalog.forum, descriptor)
        XCTAssertEqual(try mac.renderPersonalForum(descriptor, snapshot: corpus), .badgePill(text: "Private decision"))
        XCTAssertThrowsError(try phone.renderPersonalForum(descriptor, snapshot: corpus))
    }

    private func signed(id: String, key: Curve25519.Signing.PrivateKey, publisher: String, permissions: String,
                        source: String, version: String = "1.0.0") throws -> (Data, RegistryPackage) {
        let coder = JSONEncoder()
        coder.outputFormatting = [.withoutEscapingSlashes]
        let quoted = String(decoding: try coder.encode(source), as: UTF8.self)
        let message = "[\"vapor-vpkg-v1\",\"\(id)\",\"\(version)\"," + permissions + "," + quoted + "]"
        let sig = try key.signature(for: Data(message.utf8)).map { String(format: "%02x", $0) }.joined()
        let raw = Data(("{\"id\":\"\(id)\",\"version\":\"\(version)\",\"permissions\":" + permissions + ",\"source\":" + quoted + ",\"signature\":\"" + sig + "\"}").utf8)
        let digest = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
        let record = RegistryPackage(id: id, version: version, publisher: publisher, sha256: digest, bytes: Int64(raw.count))
        return (raw, record)
    }

}
#endif
