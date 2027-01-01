// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class PhoneConversationPanelTests: XCTestCase, @unchecked Sendable {
    private let subject = FieldSubject(kind: .session, id: "fixture", host: "studio", project: "build")

    // spec[verify field.tab.forum-pinned+2]
    func testBothKindsStartWithForumAndCloseToAnEmptyPicker() throws {
        for kind: FieldSubject.Kind in [.session, .mission] {
            var page = ConversationPanel.phone(FieldSubject(kind: kind, id: "fixture", host: "studio", project: "build"))
            XCTAssertEqual(page.tabs.map(\.app), [.forum])
            XCTAssertTrue(try XCTUnwrap(page.tabs.first).isPinned)
            XCTAssertTrue(try XCTUnwrap(page.closingOnPhone(page.tabs[0])).tabs.isEmpty)
            for app: ConversationPanel.App in [.browser, .music, .links, .notes, .files] {
                page = try XCTUnwrap(page.selectingOnPhone(app))
                XCTAssertEqual(page.focus, app.rawValue)
            }
            let ids = page.tabs.map(\.id)
            XCTAssertEqual(ids.count, 6)
            page = try XCTUnwrap(page.selectingOnPhone(.links))
            XCTAssertEqual(page.tabs.map(\.id), ids)
            XCTAssertTrue(page.tabs.allSatisfy { $0.target == nil })
            page = try XCTUnwrap(page.closingOnPhone(page.tabs[3]))
            XCTAssertEqual(page.focus, ids[4])
            while let last = page.tabs.last {
                page = try XCTUnwrap(page.closingOnPhone(last))
                XCTAssertEqual(page.focus, page.tabs.last?.id)
            }
            XCTAssertNil(page.focus)
            XCTAssertEqual(page.selectingOnPhone(.forum)?.tabs.count, 1)
        }
    }

    func testSelectingNotesRetainsTheReviewedRecordingAndStaysLocalToTheVisit() throws {
        let note = UUID().uuidString.lowercased()
        let reviewed = ConversationPanel.phoneNotes(for: try .init(subject), latest: note)
        let other = try XCTUnwrap(reviewed.selectingOnPhone(.files))
        let again = try XCTUnwrap(other.selectingOnPhone(.notes))
        XCTAssertEqual(again.focus, "notes")
        XCTAssertEqual(again.tabs.first { $0.id == "notes" }?.target, note)
        XCTAssertEqual(reviewed.tabs.count, 2)
        let reopened = ConversationPanel.phone(subject)
        XCTAssertEqual(reopened.tabs.count, 1)
        XCTAssertNil(reopened.closingOnPhone(try XCTUnwrap(again.tabs.last)))
    }

    // spec[verify ui.layout.built-in]
    func testEarlierHostSuggestionIsInertAlongsideAnInstalledTab() throws {
        let draft = "draft-v1.aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.cards.note-url-tag"
        let bytes = Data("""
        {"host_id":"studio","kind":"session","id":"fixture","revision":5,"focus":"draft","tabs":[
        {"id":"forum","app":"forum","title":"Forum"},
        {"id":"draft","app":"custom","title":"Reading list","target":"\(draft)"},
        {"id":"saved","app":"custom","title":"Books","target":"installed-1"}]}
        """.utf8)
        let panel = try ConversationPanel.read(bytes, for: subject)
        XCTAssertEqual(panel.tabs.map(\.installedAppTarget), [nil, nil, "installed-1"])
        let saved = try XCTUnwrap(panel.adding(.links))
        XCTAssertEqual(saved.tabs[1].target, draft)
        XCTAssertEqual(saved.tabs[2].installedAppTarget, "installed-1")
    }

    func testInstalledAppPinUsesOnlyItsInstallationAndName() throws {
        let page = ConversationPanel.phone(subject)
        let raw = Data(#"""
        {"id":"installed-1","mine":true,"history":[],
         "view":{"format":"vapor-app-v1","id":"books","version":1,"name":"Reading","itemLabel":"Book","query":"items.list","layout":"list","fields":["note"]},
         "items":[{"id":"one","favorite":false,"values":{"title":"Private entry","note":"","url":"","date":"","tag":""}}]}
        """#.utf8)
        let app = try JSONDecoder().decode(NativeApp.self, from: raw)
        let selected = try XCTUnwrap(page.selectingOnPhone(.custom, installed: app))
        XCTAssertEqual(selected.tabs.last?.title, "Reading")
        XCTAssertEqual(selected.tabs.last?.target, "installed-1")
        XCTAssertEqual(selected.selectingOnPhone(.custom, installed: app)?.tabs.count, 2)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(selected), as: UTF8.self).contains("Private entry"))
        XCTAssertNil(page.selectingOnPhone(.custom))
        XCTAssertNil(page.selectingOnPhone(.links, installed: app))
        for name in ["", "Line\nBreak", "Control\u{202e}"] {
            var bad = app.view
            bad.name = name
            let installed = NativeApp(id: app.id, view: bad, base: nil, mine: true, items: [], history: [])
            XCTAssertNil(page.selectingOnPhone(.custom, installed: installed))
        }
    }

    func testEditMovesOnlyTheSelectedLocalTabAndSurvivesSavingTheNextNote() throws {
        let key = try MeetingNote.Subject(subject)
        let note = UUID().uuidString.lowercased()
        let panel = ConversationPanel.phoneNotes(for: key, latest: note)
        let tab = panel.tabs[1]
        let changed = try XCTUnwrap(panel.editingOnPhone(tab, title: " Planning ", pinned: false, position: 0))
        XCTAssertEqual(changed.tabs.map(\.title), ["Planning", "Forum"])
        XCTAssertEqual(changed.tabs[0].target, note)
        XCTAssertFalse(changed.tabs[0].isPinned)
        XCTAssertEqual(changed.focus, tab.id)
        XCTAssertNil(changed.editingOnPhone(tab, title: "Stale", pinned: true, position: 0))
        for invalid in ["   ", "a\nb", "A\u{202e}B", String(repeating: "é", count: 65)] {
            XCTAssertNil(panel.editingOnPhone(tab, title: invalid, pinned: true, position: 0))
        }
        for position in [-1, 2] {
            XCTAssertNil(panel.editingOnPhone(tab, title: "Valid", pinned: true, position: position))
        }
        let next = try XCTUnwrap(changed.openingOnPhone(key, latest: UUID().uuidString.lowercased()))
        XCTAssertEqual(next.tabs.map(\.title), ["Planning", "Forum"])
        XCTAssertFalse(next.tabs[0].isPinned)
        XCTAssertNotEqual(next.tabs[0].target, note)
    }

    @MainActor
    func testReturnFindsOnlyPinsForTheSameRecordAndDropsAllReadTargets() async throws {
        let history = PhonePanels()
        let row = handoff()
        let owner = try XCTUnwrap(history.visit(row))
        let key = try MeetingNote.Subject(subject)
        let note = UUID().uuidString.lowercased()
        let panel = ConversationPanel.phoneNotes(for: key, latest: note)
        let moved = try XCTUnwrap(panel.editingOnPhone(panel.tabs[1], title: "Plan", pinned: true, position: 0))
        let pin = try XCTUnwrap(PhoneBrowserPin(row, current: row, visit: UUID()))
        let offered = moved.sharingOnPhone(pin, for: subject)
        XCTAssertNil(offered.editingOnPhone(ConversationPanel.sharedBrowser, title: "Browser", pinned: false, position: 0))
        owner.save(offered, selected: moved.tabs.first)
        let restored = try XCTUnwrap(history.visit(row)?.layout)
        XCTAssertEqual(restored.tabs.map(\.title), ["Plan", "Forum"])
        XCTAssertEqual(restored.focus, "notes")
        XCTAssertTrue(restored.tabs.allSatisfy { $0.target == nil })
        XCTAssertNil(PhonePanels().visit(row)?.layout)
        for change in [handoff(host: "other"), handoff(id: "other"), handoff(project: "other"),
                       handoff(account: "other"), handoff(wrapper: "other"), handoff(native: "other")] {
            XCTAssertNil(history.visit(change)?.layout)
        }
        let mission = FieldSubject(kind: .mission, id: "fixture", host: "studio", project: "build")
        let visit = try XCTUnwrap(history.mission(mission))
        XCTAssertNil(visit.layout)
        visit.save(moved, selected: moved.tabs.first)
        XCTAssertNil(visit.layout)
        let start = ConversationPanel.phone(mission)
        let empty = try XCTUnwrap(start.closingOnPhone(start.tabs[0]))
        visit.save(empty, selected: nil)
        XCTAssertEqual(history.mission(mission)?.layout?.tabs, [])
        XCTAssertEqual(owner.layout, restored)
        let unpinned = try XCTUnwrap(restored.editingOnPhone(restored.tabs[0], title: "Plan", pinned: false, position: 0))
        owner.save(unpinned, selected: unpinned.tabs.first)
        XCTAssertEqual(owner.layout?.tabs.map(\.title), ["Forum"])
        XCTAssertEqual(owner.layout?.focus, "forum")
    }

    @MainActor
    func testAReplacedVisitCannotOverwriteTheNewLayoutAndTheHistoryStaysBounded() async throws {
        let history = PhonePanels()
        let original = try XCTUnwrap(history.visit(handoff()))
        let next = try XCTUnwrap(history.visit(handoff(wrapper: "replacement")))
        let panel = ConversationPanel.phone(subject)
        let music = try XCTUnwrap(panel.selectingOnPhone(.music))
        next.save(music, selected: music.tabs.last)
        original.save(panel, selected: panel.tabs.first)
        XCTAssertEqual(next.layout?.focus, "music")
        XCTAssertEqual(original.layout?.focus, "forum")
        for number in 0..<63 {
            let visit = try XCTUnwrap(history.visit(handoff(id: "session-\(number)")))
            let other = ConversationPanel.phone(visit.subject)
            visit.save(other, selected: other.tabs.first)
        }
        XCTAssertNil(next.layout)
        XCTAssertEqual(original.layout?.focus, "forum")
        let fresh = PhonePanels()
        XCTAssertNil(fresh.visit(handoff())?.layout)
        XCTAssertNil(history.visit(handoff(host: "")))
        XCTAssertNil(history.mission(subject))
    }

    func testSavingAnotherMeetingPreservesOpenTabsAndDoesNotRestoreClosedOnes() throws {
        let key = try MeetingNote.Subject(subject)
        let page = ConversationPanel.phone(subject)
        let music = try XCTUnwrap(page.selectingOnPhone(.music))
        let closed = try XCTUnwrap(music.closingOnPhone(try XCTUnwrap(music.tabs.first)))
        let first = try XCTUnwrap(closed.openingOnPhone(key, latest: UUID().uuidString.lowercased()))
        let saved = UUID().uuidString.lowercased()
        let second = try XCTUnwrap(first.openingOnPhone(key, latest: saved))
        XCTAssertEqual(second.tabs.map(\.app), [.music, .notes])
        XCTAssertEqual(second.tabs.last?.target, saved)
        XCTAssertEqual(second.focus, "notes")
        let wrong = FieldSubject(kind: .session, id: subject.id, host: "elsewhere", project: subject.project)
        XCTAssertNil(first.openingOnPhone(try .init(wrong), latest: saved))
        XCTAssertNil(first.openingOnPhone(key, latest: "../other"))
    }

    private func handoff(host: String = "studio", id: String = "fixture", project: String = "build",
                         account: String = "account", wrapper: String = "wrapper", native: String = "native",
                         request: String = "a", shared: Bool = true, primary: Bool = true,
                         attention: AttentionKind = .question, state: TaskState = .waiting) -> TaskRecord {
        TaskRecord(id: id, prompt: "Private message", title: "Build", provider: .codex, cwd: "/build",
                   project: project, rexSession: "build", accountId: account, sessionId: wrapper,
                   state: state, headline: "", createdAtSecs: 10, updatedAtSecs: 20, hostId: host,
                   attention: TaskAttention(kind: attention, message: "Continue", sinceSecs: 20),
                   facets: ["vapor.native_session": .object(["id": .string(native)]),
                            "vapor.browser": .object(["kind": .string("handoff"), "count": .int(1),
                                "request_id": .string(String(repeating: request, count: 64)),
                                "shared": .bool(shared), "primary": .bool(primary)])])
    }

    // spec[verify view.browser.pin] spec[verify notification.browser.private]
    func testSharedBrowserPinRequiresTheSelectedLiveHandoffToRemainPrimary() throws {
        let row = handoff()
        let visit = UUID()
        let pin = try XCTUnwrap(PhoneBrowserPin(row, current: row, visit: visit))
        XCTAssertEqual(pin, PhoneBrowserPin(row, current: row, visit: visit))
        XCTAssertNotEqual(pin, PhoneBrowserPin(row, current: row, visit: UUID()))
        for changed in [handoff(host: "other"), handoff(id: "other"), handoff(project: "other"),
                        handoff(account: "other"), handoff(wrapper: "other"), handoff(native: "other"),
                        handoff(request: "b"), handoff(request: "Z"), handoff(shared: false),
                        handoff(primary: false), handoff(attention: .permission), handoff(state: .exited)] {
            XCTAssertNil(PhoneBrowserPin(row, current: changed, visit: visit))
            XCTAssertNil(PhoneBrowserPin(changed, current: row, visit: visit))
        }
    }

    // spec[verify view.browser.pin]
    // spec[verify field.agent.visibility+2]
    func testBrowserWithdrawalRemovesOnlyTheAutomaticTabAndPreservesFocus() throws {
        let row = handoff()
        let pin = try XCTUnwrap(PhoneBrowserPin(row, current: row, visit: UUID()))
        let before = try XCTUnwrap(ConversationPanel.phone(subject).selectingOnPhone(.files))
        let offered = before.sharingOnPhone(pin, for: subject)
        XCTAssertEqual(offered.tabs.map(\.app), [.forum, .files, .browser])
        XCTAssertEqual(offered.focus, before.focus)
        XCTAssertEqual(offered.tabs.last, ConversationPanel.sharedBrowser)
        XCTAssertEqual(offered.sharingOnPhone(pin, for: subject), offered)
        XCTAssertEqual(offered.sharingOnPhone(nil, for: subject), before)
        let encoded = String(decoding: try JSONEncoder().encode(offered), as: UTF8.self)
        XCTAssertFalse(encoded.contains(pin.requestID))
        XCTAssertFalse(encoded.contains(row.prompt))
        let manual = try XCTUnwrap(before.selectingOnPhone(.browser))
        XCTAssertEqual(manual.sharingOnPhone(pin, for: subject).sharingOnPhone(nil, for: subject), manual)
        for other in [FieldSubject(kind: .mission, id: "fixture", host: "studio", project: "build"),
                      FieldSubject(kind: .session, id: "fixture", host: "other", project: "build"),
                      FieldSubject(kind: .session, id: "fixture", host: "studio", project: "other")] {
            XCTAssertEqual(before.sharingOnPhone(pin, for: other), before)
        }
    }

    // spec[verify session.live.revocation]
    @MainActor func testAnOldTapCannotFetchAnIdenticalOfferAfterReconnect() async throws {
        let links = NearbyReading.Reader()
        let files = NearbyFilePreview.Reader()
        XCTAssertNil(PhonePanelOffer(links: links, files: files, subject: subject, current: { true }))
        let host = NearbyReading.Publisher()
        let visit = UUID()
        host.attach(visit, subject: subject)
        let pdf = try host.share(visit: visit, subject: subject, title: "Build", site: "example.org",
                                 pdf: true, summary: "", markdown: "Page one", recheck: {})
        links.update(pdf)
        let previous = try XCTUnwrap(PhonePanelOffer(links: links, files: files, subject: subject, current: { true }))
        XCTAssertEqual(previous.app, .links)
        XCTAssertEqual(previous.title, "Build")
        XCTAssertEqual(previous.detail, "example.org")
        let elsewhere = FieldSubject(kind: .session, id: "fixture", host: "another", project: "build")
        XCTAssertNil(previous.visible(in: elsewhere))
        XCTAssertFalse(previous.open(in: elsewhere))
        XCTAssertNil(links.pending)
        links.update(pdf)
        XCTAssertEqual(previous, PhonePanelOffer(links: links, files: files, subject: subject, current: { true }))
        links.update(nil)
        XCTAssertNil(previous.visible(in: subject))
        XCTAssertFalse(previous.open(in: subject))
        links.update(pdf)
        XCTAssertFalse(previous.open(in: subject))
        XCTAssertNil(links.pending)
        let current = try XCTUnwrap(PhonePanelOffer(links: links, files: files, subject: subject, current: { true }))
        XCTAssertNotEqual(previous, current)
        XCTAssertTrue(current.open(in: subject))
        let frame = try XCTUnwrap(links.pending)
        try links.receive(await host.frame(frame.index, visit: visit), for: frame)
        XCTAssertEqual(links.article?.markdown, "Page one")
        links.update(nil)
        XCTAssertNil(links.article)
    }

    // spec[verify files.preview.directory] spec[verify session.live.revocation]
    @MainActor func testAFileTabRequiresOneCurrentOfferAndDoesNotRequestBytesUntilTapped() async throws {
        let links = NearbyReading.Reader()
        let files = NearbyFilePreview.Reader()
        let visit = UUID()
        let host = NearbyFilePreview.Publisher()
        let data = Data("Visible on request".utf8)
        let digest = TelemetryHash.sha256(Array(data)).map { String(format: "%02x", $0) }.joined()
        let record = try XCTUnwrap(NearbyFilePreview.Selection(file: "f_" + String(repeating: "1", count: 26),
            mime: "text/plain", bytes: data.count, sha256: digest))
        host.attach(visit, subject: subject) { _, index in index == nil ? Data() : data }
        let file = try await host.approve(record, subject: subject, visit: visit)
        files.update(file)
        @MainActor final class Access { var current = true }
        let access = Access()
        let tab = try XCTUnwrap(PhonePanelOffer(links: links, files: files, subject: subject, current: { access.current }))
        XCTAssertEqual(tab.app, .files)
        XCTAssertEqual(tab.title, "Shared text")
        XCTAssertFalse(tab.detail.isEmpty)
        for other in [FieldSubject(kind: .mission, id: "fixture", host: "studio", project: "build"),
                      FieldSubject(kind: .session, id: "other", host: "studio", project: "build"),
                      FieldSubject(kind: .session, id: "fixture", host: "elsewhere", project: "build"),
                      FieldSubject(kind: .session, id: "fixture", host: "studio", project: "other")] {
            XCTAssertNil(tab.visible(in: other))
            XCTAssertFalse(tab.open(in: other))
        }
        access.current = false
        XCTAssertNil(tab.visible(in: subject))
        XCTAssertFalse(tab.open(in: subject))
        XCTAssertNil(PhonePanelOffer(links: links, files: files, subject: subject, current: { access.current }))
        XCTAssertNil(files.request)
        access.current = true
        let other = NearbyReading.Publisher()
        other.attach(visit, subject: subject)
        links.update(try other.share(visit: visit, subject: subject, title: "Build", site: "example.org",
                                     pdf: false, summary: "", markdown: "Unrelated", recheck: {}))
        XCTAssertNil(PhonePanelOffer(links: links, files: files, subject: subject, current: { true }))
        XCTAssertNil(tab.visible(in: subject))
        XCTAssertFalse(tab.open(in: subject))
        XCTAssertNil(files.request)
        links.update(nil)
        files.update(nil)
        files.update(file)
        XCTAssertFalse(tab.open(in: subject))
        let reissued = try XCTUnwrap(PhonePanelOffer(links: links, files: files, subject: subject, current: { true }))
        XCTAssertTrue(reissued.open(in: subject))
        let request = try XCTUnwrap(files.request)
        try files.receive(await host.frame(request, visit: visit), for: request)
        XCTAssertEqual(files.content, data)
        files.update(nil)
        XCTAssertNil(files.content)
    }
}
