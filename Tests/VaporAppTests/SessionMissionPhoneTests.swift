// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import AppKit
import SwiftUI
import XCTest
import VaporMacCore
@testable import VaporTabLink
@testable import VaporUI
@testable import VaporApp

@MainActor private final class SessionMissionPair {
    @Observable final class Visit { var active = true; var owner = "synthetic" }
    let visit = Visit()
    let host: SessionMissionFixture
    let editor: SessionMissionModel
    private(set) var desk: SessionMissionPhone
    private var viewer: (@MainActor (Data, String) throws -> NearbyScheduleViewer)?
    private(set) var phone: PhoneSessionMissionLink!
    private var transfer: Task<Void, Never>?

    init(_ host: SessionMissionFixture, dropKeep: Bool = false) async throws {
        self.host = host
        let target = try host.target()
        editor = SessionMissionModel(target: target) { selected, args, body in
            let result = try await host.run(selected, args, body)
            if dropKeep, args[1] == "keep" { throw URLError(.networkConnectionLost) }
            return result
        }
        await editor.read(while: { true })
        let access = SessionMissionPhone.Access(task: host.session(), current: { [visit] in visit.active },
                                               owner: { [visit] in visit.owner })
        guard let desk = SessionMissionPhone(editor: editor, access: access) else { throw CancellationError() }
        self.desk = desk
    }

    func wait(_ ready: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(6)
        while !ready(), .now < end { try await Task.sleep(for: .milliseconds(5)) }
        guard ready() else { throw URLError(.timedOut) }
    }

    func connect() async throws {
        if phone != nil {
            desk.stop()
            await editor.read(while: { true })
            let access = SessionMissionPhone.Access(task: host.session(), current: { [visit] in visit.active },
                                                   owner: { [visit] in visit.owner })
            desk = try XCTUnwrap(SessionMissionPhone(editor: editor, access: access))
        }
        var listener: NearbyScheduleHost?
        await desk.start { identity, review in
            let server = try NearbyScheduleHost(binding: identity, purpose: .sessionMission, loopback: true, review: review)
            listener = server
            return server
        }
        let mac = try XCTUnwrap(listener)
        try await wait { mac.port != nil }
        let port = try XCTUnwrap(mac.port)
        viewer = { key, code in
            try NearbyScheduleViewer(binding: key, code: code, purpose: .sessionMission, loopback: port)
        }
        if phone == nil {
            let access = PhoneMissionAccess.Schedule(owner: { [visit] in visit.owner },
                scanner: { _, _ in AnyView(EmptyView()) }, channel: { [weak self] key, code in
                    guard let open = self?.viewer else { throw CancellationError() }
                    return try open(key, code)
                })
            phone = PhoneSessionMissionLink(task: host.session(), access: access, current: { [visit] in visit.active })
        }
        let code = try XCTUnwrap(mac.code)
        let task = Task { await self.phone.connect(code) }
        defer { task.cancel() }
        try await wait { self.phone.action != nil || self.phone.interrupted }
        XCTAssertEqual(phone.action?.action, host.kept ? .prompt : .keep)
        XCTAssertEqual(phone.match.count, 8)
        XCTAssertEqual(phone.match, desk.match)
        XCTAssertNil(desk.code)
        XCTAssertTrue(host.sends.isEmpty)
        XCTAssertTrue(host.keepIDs.isEmpty)
    }

    func propose(_ text: String = "") async throws -> SessionMissionPhone.Proposal {
        let offer = try XCTUnwrap(phone.action)
        if offer.action == .prompt { phone.edit(text) }
        let draft = phone.draft
        transfer = Task { await self.phone.propose(offer, draft: draft) }
        try await wait { self.desk.request != nil }
        let request = try XCTUnwrap(desk.request)
        XCTAssertEqual(request.text, offer.action == .prompt ? text : nil)
        XCTAssertTrue(host.sends.isEmpty)
        XCTAssertTrue(host.keepIDs.isEmpty)
        return request
    }

    func finish(_ expected: NearbySessionMission.State) async throws {
        try await wait { self.phone.outcome != nil }
        XCTAssertEqual(phone.outcome, expected)
        XCTAssertFalse(phone.canPropose)
        XCTAssertNil(desk.request)
    }

    func close() {
        transfer?.cancel()
        desk.stop()
        phone?.leave()
    }
}

@MainActor final class SessionMissionPhoneTests: XCTestCase {
    // spec[verify mission.keep.no-copy] spec[verify mission.domain.prompt-into]
    func testReviewTheActionOnMacBeforeAnythingIsKeptOrQueued() async throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let directory = ProcessInfo.processInfo.environment["VLINT_WALK_DIR"].map { URL(fileURLWithPath: $0) }
        for width in [320, 720] {
            for state in ["keep", "decline", "prompt", "withdraw"] {
                let fixture = SessionMissionFixture()
                fixture.kept = state != "keep"
                let pair = try await SessionMissionPair(fixture)
                defer { pair.close() }
                try await pair.connect()
                _ = try await pair.propose("Check the revised release notes.\nKeep the old screenshots for comparison.")
                let size = CGSize(width: CGFloat(width), height: 340)
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
                let root = NSHostingView(rootView: SessionMissionPhoneReview(link: pair.desk, close: pair.close)
                    .padding(12).frame(width: size.width, height: size.height, alignment: .topLeading)
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                    .background(VaporTheme.panelBg).foregroundStyle(VaporTheme.ink)
                    .preferredColorScheme(.dark).environment(\.accessibilityEnabled, true))
                root.sizingOptions = []
                root.frame = NSRect(origin: .zero, size: size)
                root.appearance = NSAppearance(named: .darkAqua)
                root.wantsLayer = true
                window.contentView = root
                defer { window.contentView = nil }

                let choice = state == "decline" ? "decline" : "allow"
                let label = state == "decline" ? "Decline" : state == "keep" ? "Keep as Mission" : "Queue prompt"
                let button = try SnapshotRenderer.element(in: root, id: "vapor.session.mission.phone." + choice,
                                                          text: label, enabled: true)
                _ = try SnapshotRenderer.element(in: root, text: "Compare on iPhone · " + pair.phone.match)
                XCTAssertFalse(window.isVisible)
                func capture(_ name: String) throws {
                    if let directory {
                        let url = directory.appendingPathComponent("kept-\(name)-\(width).png")
                        try SnapshotRenderer.writePNG(root, to: url, size: size)
                    }
                }
                if state == "keep" || state == "prompt" { try capture(state) }
                XCTAssertTrue(fixture.sends.isEmpty)
                XCTAssertTrue(fixture.keepIDs.isEmpty)
                if state == "withdraw" {
                    // Withdraw without pressing any button. The visible review
                    // must dismiss itself and retire the pending approval.
                    pair.visit.active = false
                    try await pair.wait { pair.desk.ended && pair.desk.request == nil }
                    XCTAssertTrue(fixture.sends.isEmpty)
                    continue
                }
                XCTAssertEqual(button.accessibilityPerformPress?(), true)
                try await pair.finish(state == "keep" ? .kept : state == "decline" ? .declined : .queued)
                XCTAssertEqual(fixture.sends.count, state == "prompt" ? 1 : 0)
                XCTAssertEqual(fixture.keepIDs.count, state == "keep" ? 1 : 0)
                let receipt = state == "keep" ? "Session kept. No new work started."
                    : state == "decline" ? "Request declined." : "Prompt queued."
                _ = try SnapshotRenderer.element(in: root, id: "vapor.session.mission.phone.result", text: receipt)
                try capture(state == "keep" ? "saved" : state == "decline" ? "declined" : "queued")
            }
        }
    }

    func testOneLocalApprovalPerActionWithVerifiedReadAfterEachLostReply() async throws {
        let host = SessionMissionFixture()
        let keep = try await SessionMissionPair(host, dropKeep: true)
        defer { keep.close() }
        try await keep.connect()
        let first = try await keep.propose()
        keep.desk.answer(true, for: first)
        keep.desk.answer(true, for: first)
        try await keep.finish(.kept)
        XCTAssertEqual(host.keepIDs.count, 1)
        XCTAssertEqual(keep.editor.mission, host.actor)
        XCTAssertTrue(host.sends.isEmpty)
        XCTAssertEqual(host.commands.map { $0[1] }, ["kept", "kept", "keep", "kept"])
        host.keepIDs.removeAll()

        host.failSend = true
        host.result = "planned"
        let next = try await SessionMissionPair(host)
        defer { next.close() }
        try await next.connect()
        let prompt = "Test the revised report.\nKeep the two launch notes."
        let request = try await next.propose(prompt)
        next.desk.answer(true, for: first)
        next.desk.answer(true, for: try request.offer.propose("Different"))
        XCTAssertTrue(host.sends.isEmpty)
        XCTAssertNotNil(next.desk.request)
        next.desk.answer(true, for: request)
        try await next.finish(.waiting)
        XCTAssertEqual(host.sends.count, 1)
        XCTAssertEqual(try host.submittedID(), next.editor.receipt?.id)
        XCTAssertEqual(host.commands.suffix(2).map { $0[1] }, ["prompt", "request"])
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: host.sends[0]) as? [String: Any])
        XCTAssertEqual(body["prompt"] as? String, prompt)
        XCTAssertNil(next.editor.phoneChoice)
        XCTAssertTrue(next.phone.draft.isEmpty)
    }

    func testRefusalStaleRevisionWithdrawnApprovalAndChangedAccountCannotStartAnything() async throws {
        enum Failure { case declined, stale, disconnect, account, away, paused }
        for failure in [Failure.declined, .stale, .disconnect, .account, .away, .paused] {
            let host = SessionMissionFixture()
            host.kept = true
            let pair = try await SessionMissionPair(host)
            defer { pair.close() }
            try await pair.connect()
            let proposal = try await pair.propose("Find broken links")
            switch failure {
            case .stale: host.revision += 1
            case .disconnect:
                pair.phone.leave()
                try await pair.wait { pair.desk.ended }
            case .account: pair.visit.owner = "different"
            case .away: pair.visit.active = false
            case .paused: host.ready = false
            case .declined: break
            }
            pair.desk.answer(failure != .declined, for: proposal)
            try await pair.wait { pair.desk.ended }
            if failure == .declined || failure == .stale || failure == .paused {
                try await pair.finish(failure == .declined ? .declined : .changed)
                XCTAssertEqual(pair.phone.draft, "Find broken links")
            }
            XCTAssertNil(pair.desk.request)
            XCTAssertTrue(host.sends.isEmpty)
            XCTAssertTrue(host.keepIDs.isEmpty)
            XCTAssertTrue(pair.editor.draft.isEmpty)
        }
    }

    func testFreshCodePreservesOnlyTheSameVisitsDeclinedOrChangedDraft() async throws {
        for stale in [false, true] {
            let host = SessionMissionFixture()
            host.kept = true
            let pair = try await SessionMissionPair(host)
            defer { pair.close() }
            try await pair.connect()
            let original = try await pair.propose("Compare the release notes.")
            if stale { host.revision += 1 }
            pair.desk.answer(stale, for: original)
            try await pair.finish(stale ? .changed : .declined)
            XCTAssertTrue(pair.phone.canScan)
            try await pair.connect()
            XCTAssertNotEqual(pair.phone.action, original.offer)
            XCTAssertEqual(pair.phone.draft, "Compare the release notes.")
            await pair.phone.propose(original.offer, draft: pair.phone.draft)
            XCTAssertNil(pair.desk.request)
            let next = try await pair.propose(pair.phone.draft)
            pair.desk.answer(false, for: next)
            try await pair.finish(.declined)
            pair.visit.owner = "other"
            await pair.phone.connect(ReviewPurpose.sessionMission.prefix + "unused")
            XCTAssertFalse(pair.phone.active)
            XCTAssertTrue(pair.phone.draft.isEmpty)
            XCTAssertTrue(host.sends.isEmpty)
        }
    }

    func testEditorDepartureImmediatelyRevokesPendingReview() async throws {
        let host = SessionMissionFixture()
        host.kept = true
        let pair = try await SessionMissionPair(host)
        defer { pair.close() }
        try await pair.connect()
        let proposal = try await pair.propose("Compare reports")
        pair.editor.leave()
        XCTAssertTrue(pair.desk.ended)
        XCTAssertNil(pair.desk.request)
        pair.desk.answer(true, for: proposal)
        try await pair.wait { pair.phone.interrupted }
        XCTAssertEqual(pair.phone.outcome, .unconfirmed)
        XCTAssertFalse(pair.phone.canScan)
        XCTAssertTrue(host.sends.isEmpty)
    }

    func testNoReceiptNeverReplaysPromptOrOverwritesAnExistingDraft() async throws {
        let host = SessionMissionFixture()
        host.kept = true
        host.failSend = true
        let pair = try await SessionMissionPair(host)
        defer { pair.close() }
        try await pair.connect()
        let offer = try XCTUnwrap(pair.phone.action)
        pair.phone.edit("Café")
        await pair.phone.propose(offer, draft: "Cafe\u{301}")
        XCTAssertNil(pair.desk.request)
        let proposal = try await pair.propose("Run tests")
        pair.desk.answer(true, for: proposal)
        try await pair.finish(.unconfirmed)
        await pair.phone.propose(offer, draft: "Run tests")
        XCTAssertEqual(host.sends.count, 1)
        XCTAssertEqual(host.commands.filter { $0[1] == "request" }.count, 1)
        XCTAssertFalse(pair.phone.canScan)
        XCTAssertNil(pair.editor.phoneChoice)
        XCTAssertEqual(pair.editor.pending?.text, "Run tests")
        let other = try host.make()
        await other.read(while: { true })
        other.change("From Mac")
        XCTAssertNil(other.phoneChoice)
    }

    func testNoWorkForChangedPhoneSessionOrAlteredPayload() async throws {
        let host = SessionMissionFixture()
        let key = try NearbySessionMission.binding(host.session(), owner: "a")
        for row in [host.session(pid: 55), host.session(project: "other"), host.session(account: "other"),
                    host.session(wrapper: "another")] {
            XCTAssertNotEqual(try NearbySessionMission.binding(row, owner: "a"), key)
        }
        XCTAssertNotEqual(try NearbySessionMission.binding(host.session(), owner: "b"), key)
        XCTAssertThrowsError(try NearbySessionMission.binding(host.session(state: .launching), owner: "a"))
        let nonce = UUID()
        let hello = try MissionWire.encode(nonce)
        let offer = try NearbySessionMission.Offer(first: hello, action: .keep)
        let other = try NearbySessionMission.Offer(first: hello, action: .prompt)
        XCTAssertThrowsError(try offer.propose("Hidden work"))
        XCTAssertThrowsError(try other.propose(""))
        XCTAssertThrowsError(try other.propose("Read\u{1b}[2Jhidden"))
        XCTAssertThrowsError(try other.propose("Read\u{202e}hidden"))
        let visible = "Read عربي\n\t👩‍💻"
        XCTAssertEqual(try other.propose(visible).text, visible)
        XCTAssertThrowsError(try other.propose(String(repeating: "á", count: 4097)))
        XCTAssertThrowsError(try NearbySessionMission.Offer.read(MissionWire.encode(offer), request: UUID()))
        let keep = try offer.propose(nil)
        let work = try other.propose("Check")
        let raw = try MissionWire.encode(keep)
        let extra = Data(raw.dropLast()) + Data(#","command":"prompt"}"#.utf8)
        XCTAssertThrowsError(try offer.proposal(extra))
        XCTAssertThrowsError(try other.proposal(raw))
        XCTAssertThrowsError(try work.receipt(keep.reply(.kept)))
        XCTAssertThrowsError(try work.receipt(work.reply(.kept)))
        let pair = try await SessionMissionPair(host)
        defer { pair.close() }
        try await pair.connect()
        pair.visit.active = false
        await pair.phone.propose(try XCTUnwrap(pair.phone.action), draft: "")
        XCTAssertNil(pair.desk.request)
        XCTAssertTrue(host.keepIDs.isEmpty)
    }
}
#endif
