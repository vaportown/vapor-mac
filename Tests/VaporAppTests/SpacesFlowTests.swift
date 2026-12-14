// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
#if DEBUG
import AppKit
import SwiftUI
@testable import VaporApp
#endif
import VaporMacCore
@testable import VaporUI

private actor ScriptedSpaces: SpaceServing {
    typealias Reply = Result<Data, SpaceFailure>
    private var replies: [Reply]
    private(set) var requests: [SpaceRequest] = []
    private(set) var writes: [Data] = []
    var beforeReply: (@MainActor @Sendable () -> Void)?

    init(_ replies: [Reply]) { self.replies = replies }

    func onResponse(_ action: @MainActor @Sendable @escaping () -> Void) {
        beforeReply = action
    }

    func send(_ request: SpaceRequest, token: String) async throws -> Data {
        guard token == "fixture", !replies.isEmpty else { throw SpaceFailure.unavailable }
        requests.append(request)
        if case .submit(let bytes) = request { writes.append(bytes) }
        if let beforeReply { await beforeReply() }
        return try replies.removeFirst().get()
    }
}

@MainActor
final class SpacesFlowTests: XCTestCase {
    private let space = "81231b06-f425-4c83-ac7a-dabcdb377830"
    private let post = "f2ad42d8-7e13-4e7c-a787-c9d0ab88f3d8"
    private let code = "vps_" + String(repeating: "b", count: 32)
    private var account: SpacesAccount { SpacesAccount(visit: UUID()) { "fixture" } }

    private var index: ScriptedSpaces.Reply {
        .success(Data("""
        {"code":"\(code)","spaces":[{"id":"\(space)","name":"Shelf","archived":false}],"invites":[]}
        """.utf8))
    }

    private func detail(generation: String? = nil, revision: Int = 1, archived: Bool = false,
                        withFriend: Bool = false) -> ScriptedSpaces.Reply {
        let other = withFriend ? #",{"id":"b","label":"Sam","role":"member"}"# : ""
        return .success(Data("""
        {"id":"\(space)","name":"Shelf","archived":\(archived),"role":"owner","me":"a",
         "generation":"\(generation ?? space)","audience":12,"nowMs":200,"transferTo":null,
         "members":[{"id":"a","label":"Kim","role":"owner"}\(other)],"invites":[],"offers":[],
         "items":[{"id":"\(post)","author":"a","authorLabel":"Kim","revision":\(revision),
         "title":"Read next","note":"Entry","url":"","date":"","tag":""}]}
        """.utf8))
    }

    private var receipt: ScriptedSpaces.Reply {
        .success(Data("{\"ok\":true,\"spaceId\":\"\(space)\"}".utf8))
    }

    // spec[verify shared-space.membership] spec[verify shared-space.access]
    func testSignedOutAndLateRepliesCannotRevealLists() async {
        let service = ScriptedSpaces([index, index, detail()])
        let unsigned = SpacesModel(account: nil, service: service)
        await unsigned.open()
        let unopened = await service.requests
        XCTAssertTrue(unopened.isEmpty)
        XCTAssertNil(unsigned.index)
        let model = SpacesModel(account: account, service: service)
        await service.onResponse { model.close() }
        await model.open()
        XCTAssertNil(model.index)
        @MainActor final class SignIn { var active = true }
        let signIn = SignIn()
        let scoped = SpacesModel(account: SpacesAccount(visit: UUID()) { signIn.active ? "fixture" : nil }, service: service)
        await scoped.open()
        XCTAssertNotNil(scoped.index)
        await service.onResponse { signIn.active = false }
        await scoped.open(space: space)
        XCTAssertNil(scoped.index)
        XCTAssertNil(scoped.detail)
    }

    // spec[verify shared-space.access]
    func testForegroundKeepsCodeAndDraftOnlyForTheSameMembership() async throws {
        let service = ScriptedSpaces([index, detail(), detail(), detail(revision: 2), detail(generation: post)])
        let model = SpacesModel(account: account, service: service)
        await model.open()
        await model.open(space: space)
        model.show(.people)
        model.recipient = "An invite code from a friend"
        model.suspend()
        await model.resume()
        XCTAssertEqual(model.page, .people)
        XCTAssertEqual(model.recipient, "An invite code from a friend")
        XCTAssertFalse(model.suspended)

        model.show(.edit(post))
        model.draft.title = "My draft"
        let saved = try XCTUnwrap(model.detail?.items.first)
        model.prepare(.edit(saved, model.draft))
        model.suspend()
        await model.confirm(apps: NativeAppsModel())
        let writes = await service.writes
        XCTAssertTrue(writes.isEmpty)
        await model.resume()
        XCTAssertNil(model.review)
        XCTAssertEqual(model.draft.title, "My draft")
        XCTAssertEqual(model.changedItem?.revision, 2)
        model.suspend()
        await model.resume()
        XCTAssertNil(model.detail)
        XCTAssertEqual(model.draft, NativeAppValues())
        XCTAssertEqual(model.page, .home)
    }

    // spec[verify shared-space.reader] spec[verify shared-space.private.choices]
    func testReaderAndPreferencesRequireCurrentMembership() async throws {
        let service = ScriptedSpaces([index, detail(), detail(), detail(generation: post), .failure(.unavailable)])
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SpacesModel(account: account, service: service, preferences: defaults)
        await model.open()
        await model.open(space: space, item: post)
        XCTAssertEqual(model.page, .item(post))
        let requests = await service.requests
        guard case .detail(let target, let reader) = requests.last else { return XCTFail("Missing detail read") }
        XCTAssertEqual(target, space)
        XCTAssertEqual(reader, code)
        let result = try XCTUnwrap(model.detail)
        let first = model.groups(result, design: nil).first?.value.first
        XCTAssertEqual(first?.value(.author), "Kim")
        XCTAssertEqual(first?.values.title, "Read next")
        model.customize(favorite: post)
        model.customize(design: "layout")
        await model.refresh()
        XCTAssertTrue(model.choices.favorites.contains(post))
        XCTAssertEqual(model.choices.designID, "layout")
        await model.refresh()
        XCTAssertTrue(model.choices.favorites.isEmpty)
        XCTAssertNil(model.choices.designID)
        await model.refresh()
        XCTAssertNil(model.detail)
        XCTAssertNil(model.index)
        let writes = await service.writes
        XCTAssertTrue(writes.isEmpty)
    }

    #if DEBUG
    // spec[verify shared-space.membership]
    func testFinalMemberMustReviewPermanentDeletionBeforeLeavingAnArchive() async throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let service = ScriptedSpaces([index, detail(archived: true, withFriend: true), detail(archived: true)])
        let model = SpacesModel(account: account, service: service)
        await model.open()
        await model.open(space: space)
        model.prepare(.leave)
        XCTAssertEqual(model.review?.confirmLabel, "Leave space")
        model.dismissReview()
        await model.refresh()
        model.prepare(.leave)
        XCTAssertEqual(model.review?.confirmLabel, "Leave and delete space")
        let page = SpacesView(model: model, apps: NativeAppsModel(), close: {})
            .environment(\.accessibilityEnabled, true)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        try SnapshotRenderer.renderPNG(view: page, to: url, size: CGSize(width: 320, height: 540)) { host in
            _ = try SnapshotRenderer.element(in: host, text: "You are the last member.", inScroll: true)
            _ = try SnapshotRenderer.element(in: host,
                text: "Leaving permanently deletes this archived space, all its items, and every design offer.", inScroll: true)
            _ = try SnapshotRenderer.element(in: host, id: "vapor.spaces.confirm", text: "Leave and delete space",
                                             inScroll: true, enabled: true)
        }
        let writes = await service.writes
        XCTAssertTrue(writes.isEmpty)
    }

    // spec[verify shared-space.separate+2]
    func testExplicitEntryReturnsToPersonalAppsWhenSignedOut() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let journey = try AppsJourney()
        defer { try? journey.close() }
        let page = NativeAppsPage(model: journey.model).environment(\.accessibilityEnabled, true)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        try SnapshotRenderer.renderPNG(view: page, to: url, size: CGSize(width: 320, height: 540)) { host in
            let entry = try SnapshotRenderer.element(in: host, id: "vapor.apps.spaces", inScroll: true, enabled: true)
            XCTAssertEqual(entry.accessibilityPerformPress?(), true)
            _ = try SnapshotRenderer.element(in: host, id: "vapor.spaces.message", inScroll: true)
            let back = try SnapshotRenderer.element(in: host, id: "vapor.spaces.back", enabled: true)
            XCTAssertEqual(back.accessibilityPerformPress?(), true)
            _ = try SnapshotRenderer.element(in: host, id: "vapor.apps.new", inScroll: true, enabled: true)
        }
    }

    // spec[verify shared-space.post.preview]
    func testCompactPostReviewShowsDestinationAudienceAndExactCopyBeforeConfirming() async throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let service = ScriptedSpaces([index, detail()])
        let model = SpacesModel(account: account, service: service)
        await model.open()
        await model.open(space: space)
        var fields = NativeAppValues()
        fields.title = "One book"
        fields.note = "The full note"
        model.copy(fields)
        let page = SpacesView(model: model, apps: NativeAppsModel(), close: {})
            .environment(\.accessibilityEnabled, true)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        try SnapshotRenderer.renderPNG(view: page, to: url, size: CGSize(width: 320, height: 540)) { host in
            let review = try SnapshotRenderer.element(in: host, id: "vapor.spaces.review", inScroll: true, enabled: true)
            XCTAssertEqual(review.accessibilityPerformPress?(), true)
            for text in ["Shelf", "Kim (you) · Owner", "One book", "The full note"] {
                _ = try SnapshotRenderer.element(in: host, text: text, inScroll: true)
            }
            _ = try SnapshotRenderer.element(in: host, id: "vapor.spaces.confirm", text: "Post item",
                                             inScroll: true, enabled: true)
        }
        let writes = await service.writes
        XCTAssertTrue(writes.isEmpty)
    }

    // spec[verify shared-space.post.preview] spec[verify shared-space.access]
    func testRetryPostsOnlyTheReviewedCopyAfterGoingBackToRemoveANote() async throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let service = ScriptedSpaces([index, detail(withFriend: true), .failure(.retry), receipt, detail(withFriend: true)])
        let model = SpacesModel(account: account, service: service)
        await model.open()
        await model.open(space: space)
        var fields = NativeAppValues()
        fields.title = "One book"
        fields.note = "Personal book notes"
        model.copy(fields)
        let page = SpacesView(model: model, apps: NativeAppsModel(), close: {})
            .environment(\.accessibilityEnabled, true)
        let host = NSHostingView(rootView: page)
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 720),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        @MainActor func settle(_ ready: () -> Bool) async {
            let end = ContinuousClock.now + .seconds(2)
            while !ready(), ContinuousClock.now < end { await Task.yield() }
            XCTAssertTrue(ready())
            host.layoutSubtreeIfNeeded()
        }
        @MainActor func press(_ id: String, _ title: String? = nil) throws {
            let button = try SnapshotRenderer.element(in: host, id: "vapor.spaces." + id, text: title,
                                                      inScroll: id != "back", enabled: true)
            XCTAssertEqual(button.accessibilityPerformPress?(), true)
        }
        try press("review")
        _ = try SnapshotRenderer.element(in: host, text: fields.note, inScroll: true)
        try press("back")
        XCTAssertNil(model.review)
        XCTAssertEqual(model.draft, fields)
        model.draft.note = ""
        try press("review")
        for text in ["Shelf", "Kim (you) · Owner", "Sam", fields.title] {
            _ = try SnapshotRenderer.element(in: host, text: text, inScroll: true)
        }
        let bytes = try XCTUnwrap(model.review).bytes()
        try press("confirm", "Post item")
        await settle { model.message != nil && !model.busy }
        _ = try SnapshotRenderer.element(in: host, id: "vapor.spaces.message", inScroll: true)
        let back = try SnapshotRenderer.element(in: host, id: "vapor.spaces.back")
        XCTAssertEqual(back.isAccessibilityEnabled?(), false)
        XCTAssertEqual(model.uncertain, bytes)
        try press("confirm", "Retry same request")
        await settle { model.page == .list && !model.busy }
        _ = try SnapshotRenderer.element(in: host, id: "vapor.spaces.item", inScroll: true, enabled: true)
        XCTAssertNil(model.uncertain)
        XCTAssertNil(model.review)
        let writes = await service.writes
        XCTAssertEqual(writes, [bytes, bytes])
        XCTAssertTrue(String(decoding: bytes, as: UTF8.self).contains(fields.title))
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains(fields.note))
    }
    #endif

    // spec[verify shared-space.access] spec[verify shared-space.post.preview]
    func testLostReceiptSurvivesTransientAccessChecksWithoutAutomaticWrites() async throws {
        let service = ScriptedSpaces([index, detail(), .failure(.retry), .failure(.retry), .failure(.limit),
                                      detail(), receipt, detail()])
        let model = SpacesModel(account: account, service: service)
        let apps = NativeAppsModel()
        await model.open()
        await model.open(space: space)
        model.show(.compose)
        model.draft.title = "One review"
        model.prepare(.add(model.draft))
        let command = try XCTUnwrap(model.review)
        let bytes = try command.bytes()
        await model.confirm(apps: apps)
        model.suspend()
        XCTAssertTrue(model.shouldCheckAccess)
        for _ in 0..<2 {
            await model.resume()
            XCTAssertTrue(model.suspended)
            XCTAssertFalse(model.shouldCheckAccess, "A failed check needs an explicit retry.")
            XCTAssertNotNil(model.accessNotice)
            XCTAssertEqual(model.uncertain, bytes)
            XCTAssertEqual(model.review?.requestId, command.requestId)
            await model.confirm(apps: apps)
            await model.refresh()
            model.dismissReview()
        }
        await model.resume()
        XCTAssertFalse(model.suspended)
        XCTAssertNil(model.accessNotice)
        XCTAssertEqual(model.uncertain, bytes)
        let writes = await service.writes
        XCTAssertEqual(writes, [bytes])
        await model.confirm(apps: apps)
        let reconciled = await service.writes
        XCTAssertEqual(reconciled, [bytes, bytes])
        XCTAssertNil(model.review)
        XCTAssertNil(model.uncertain)
    }

    // spec[verify shared-space.membership]
    func testFailedForegroundReadNeverReplaysAfterAccessChangesOrDiscard() async {
        for next in [detail(generation: post), .failure(.unavailable), .failure(.signIn), .failure(.retry)] {
            let service = ScriptedSpaces([index, detail(), .failure(.retry), .failure(.limit), next])
            let model = SpacesModel(account: account, service: service)
            await model.open()
            await model.open(space: space)
            model.prepare(.archive)
            await model.confirm(apps: NativeAppsModel())
            model.suspend()
            await model.resume()
            XCTAssertNotNil(model.uncertain)
            await model.resume()
            if case .failure(.retry) = next {
                XCTAssertTrue(model.suspended)
                model.close()
            }
            XCTAssertNil(model.uncertain)
            XCTAssertNil(model.review)
            XCTAssertNil(model.detail)
            XCTAssertNil(model.accessNotice)
            let writes = await service.writes
            XCTAssertEqual(writes.count, 1)
        }
    }

    func testStaleEditSurvivesOfflineRecheck() async throws {
        let service = ScriptedSpaces([index, detail(), .failure(.stale), .failure(.retry), detail(revision: 2)])
        let model = SpacesModel(account: account, service: service)
        await model.open()
        await model.open(space: space)
        model.show(.edit(post))
        model.draft.title = "One more edit"
        model.prepare(.edit(try XCTUnwrap(model.detail?.items.first), model.draft))
        await model.confirm(apps: NativeAppsModel())
        XCTAssertTrue(model.suspended)
        XCTAssertNil(model.uncertain)
        await model.resume()
        XCTAssertFalse(model.suspended)
        XCTAssertEqual(model.page, .edit(post))
        XCTAssertEqual(model.draft.title, "One more edit")
        XCTAssertEqual(model.changedItem?.revision, 2)
        XCTAssertNil(model.review)
    }

    // spec[verify shared-space.reader]
    func testBlankTagAndLiteralNoTagStaySeparate() throws {
        let json = try detail().get()
        let source = String(decoding: json, as: UTF8.self)
            .replacingOccurrences(of: #""items":["#, with: """
            "items":[{"id":"b","author":"a","authorLabel":"Kim","revision":1,
                      "title":"Another","note":"","url":"","date":"","tag":"No tag"},
            """)
        let result = try JSONDecoder().decode(SpaceDetail.self, from: Data(source.utf8))
        let design = try JSONDecoder().decode(NativeAppDesign.self, from: Data("""
        {"format":"design","id":"list","version":1,"name":"Books","itemLabel":"Book",
         "query":"all","layout":"tag","fields":["tag"]}
        """.utf8))
        let model = SpacesModel(account: nil)
        let groups = model.groups(result, design: design)
        XCTAssertEqual(groups.map(\.key), ["", "No tag"])
        XCTAssertEqual(groups.flatMap(\.value).map(\.id), [post, "b"])
    }

    #if DEBUG
    func testSuspendedReaderOffersOnlyAnAccessCheckOrDiscard() async throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let service = ScriptedSpaces([index, detail(), .failure(.retry), .failure(.limit)])
        let model = SpacesModel(account: account, service: service)
        await model.open()
        await model.open(space: space)
        model.prepare(.archive)
        await model.confirm(apps: NativeAppsModel())
        model.suspend()
        await model.resume()
        let page = SpacesView(model: model, apps: NativeAppsModel(), close: {})
            .environment(\.accessibilityEnabled, true)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        try SnapshotRenderer.renderPNG(view: page, to: url, size: CGSize(width: 320, height: 540)) { host in
            _ = try SnapshotRenderer.element(in: host, id: "vapor.spaces.checkAccess", enabled: true)
            _ = try SnapshotRenderer.element(in: host, id: "vapor.spaces.discard", enabled: true)
        }
        let calls = await service.requests
        XCTAssertEqual(calls.count, 4)
    }

    func testSearchRemainsEditableAfterListShrinks() async throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let service = ScriptedSpaces([index, detail(), detail()])
        let model = SpacesModel(account: account, service: service)
        await model.open()
        await model.open(space: space)
        model.search = "something else"
        await model.refresh()
        let page = SpacesView(model: model, apps: NativeAppsModel(), close: {})
            .environment(\.accessibilityEnabled, true)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        try SnapshotRenderer.renderPNG(view: page, to: url, size: CGSize(width: 320, height: 540)) { host in
            _ = try SnapshotRenderer.element(in: host, text: "Search", inScroll: true)
            _ = try SnapshotRenderer.element(in: host, text: "No matching items.", inScroll: true)
        }
    }
    #endif

    // spec[verify shared-space.post.preview]
    func testReviewFreezesSelectedFieldsAndRetryBytes() async throws {
        let service = ScriptedSpaces([index, detail(), .failure(.retry), .failure(.limit), receipt, detail()])
        let model = SpacesModel(account: account, service: service)
        let apps = NativeAppsModel()
        await model.open()
        await model.open(space: space)
        var values = NativeAppValues()
        values.title = "One book"
        values.note = "Review this hidden field"
        model.copy(values)
        model.prepare(.add(model.draft))
        let review = try XCTUnwrap(model.review)
        XCTAssertEqual(review.detail?.members.first?.label, "Kim")
        XCTAssertEqual(review.detail?.audience, 12)
        XCTAssertFalse(model.canRefresh)
        model.draft.title = "Changes after review"
        let before = await service.writes
        XCTAssertTrue(before.isEmpty)
        await model.confirm(apps: apps)
        model.dismissReview()
        XCTAssertNotNil(model.uncertain)
        await model.confirm(apps: apps)
        XCTAssertNotNil(model.uncertain, "Rate limiting can precede the server's receipt lookup.")
        await model.confirm(apps: apps)
        let writes = await service.writes
        XCTAssertEqual(writes, try [review.bytes(), review.bytes(), review.bytes()])
        let text = String(decoding: try XCTUnwrap(writes.first), as: UTF8.self)
        XCTAssertTrue(text.contains(values.note))
        XCTAssertFalse(text.contains("Changes after review"))
        XCTAssertNil(model.uncertain)
        XCTAssertNil(model.review)
    }

    // spec[verify shared-space.post.preview]
    func testStaleEditRequiresAnotherReviewWithNewRevision() async throws {
        let service = ScriptedSpaces([index, detail(), .failure(.stale), detail(revision: 2)])
        let model = SpacesModel(account: account, service: service)
        await model.open()
        await model.open(space: space)
        model.show(.edit(post))
        model.draft.title = "Keep my draft"
        let first = try XCTUnwrap(model.detail?.items.first)
        model.prepare(.edit(first, model.draft))
        await model.confirm(apps: NativeAppsModel())
        XCTAssertNil(model.review)
        XCTAssertNil(model.uncertain)
        XCTAssertEqual(model.page, .edit(post))
        XCTAssertEqual(model.changedItem?.revision, 2)
        XCTAssertEqual(model.draft.title, "Keep my draft")
        let writes = await service.writes
        XCTAssertEqual(writes.count, 1)
    }

    // spec[verify app.share.definition] spec[verify shared-space.copy.empty]
    func testOfferUsesSignedDesignAndRequiresExplicitInstallation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sender = NativeAppsModel(client: NativeAppsClient(directory: root.appendingPathComponent("sender")))
        let reader = NativeAppsModel(client: NativeAppsClient(directory: root.appendingPathComponent("reader")))
        await sender.load()
        await reader.load()
        await sender.apply(.create(name: "Reading list"))
        let app = try XCTUnwrap(sender.app)
        var values = NativeAppValues()
        values.title = "This stays private"
        await sender.apply(.save(app: app.id, id: nil, values: values))
        sender.library()
        let service = ScriptedSpaces([index, detail(), receipt, detail()])
        let spaces = SpacesModel(account: account, service: service, preferences: defaults)
        await spaces.open()
        await spaces.open(space: space)
        await spaces.previewDesign(app, apps: sender)
        XCTAssertNotNil(spaces.review)
        await spaces.confirm(apps: sender)
        let sent = await service.writes
        let bytes = try XCTUnwrap(sent.first)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains(values.title))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let package = try XCTUnwrap(json["package"] as? String)
        let offer = try JSONDecoder().decode(SpaceOffer.self, from: JSONSerialization.data(withJSONObject:
            ["id": post, "authorLabel": "Kim", "package": package]))
        await spaces.previewOffer(offer, apps: reader)
        XCTAssertEqual(spaces.installation?.review.kind, .add)
        XCTAssertEqual(reader.snapshot?.apps.count, 0)
        await spaces.install(apps: reader)
        let installed = try XCTUnwrap(reader.snapshot?.apps.first)
        XCTAssertTrue(installed.items.isEmpty)
        XCTAssertEqual(spaces.choices.designID, installed.id)
        spaces.copySetup()
        spaces.prepare(.create("Another shelf", "Kim"))
        let command = try XCTUnwrap(spaces.review)
        XCTAssertNil(command.detail)
        let setup = String(decoding: try command.bytes(), as: UTF8.self)
        XCTAssertFalse(setup.contains(space))
        XCTAssertFalse(setup.contains(post))
        XCTAssertFalse(setup.contains("package"))
    }
}
