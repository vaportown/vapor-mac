// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import Foundation
import SwiftUI
import XCTest
import VaporMacCore
@testable import VaporApp
@testable import VaporTabLink
@testable import VaporUI

private final class SavedIntervalRead: EditedMissionRead, @unchecked Sendable {
    override class func record(saved: Bool) -> Data {
        var text = String(decoding: super.record(saved: false), as: UTF8.self)
        if saved {
            text = text.replacingOccurrences(of: #""revision":7"#, with: #""revision":8"#)
                .replacingOccurrences(of: #""every_secs":3600"#, with: #""every_secs":7200"#)
        }
        return Data(text.utf8)
    }
}

@MainActor private final class ReviewPair {
    final class Account { var owner = "synthetic" }
    let account = Account()
    let mac: EditSession
    let phone: EditSession
    let desk: MissionScheduleDesk
    var link: PhoneScheduleLink!

    init(reader: EditedMissionRead.Type = SavedIntervalRead.self) throws {
        mac = try EditSession(reader: reader)
        phone = try EditSession(reader: reader)
        mac.draft = "Review the links every two hours."
        mac.page.chatDraft = ""
        phone.page.chatDraft = mac.draft
        let sharing = MissionConversation.ScheduleShare(owner: { [account] in account.owner },
                                                       code: { ShareChapterHistory.render($0) })
        desk = MissionScheduleDesk(mission: mac.original, model: mac.page, source: mac.source(schedule: sharing))
    }

    func close() {
        desk.close()
        link?.close()
        mac.close()
        phone.close()
    }

    func wait(_ condition: () -> Bool) async throws {
        let until = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(5)) }
        guard condition() else {
            XCTFail("Timed out in \(desk.step), phone says \(phone.page.chatEdit.message ?? "waiting")")
            throw URLError(.timedOut)
        }
    }

    func connect() async throws {
        var started: NearbyScheduleHost?
        await desk.start { binding, review in
            let host = try NearbyScheduleHost(binding: binding, loopback: true, review: review)
            started = host
            return host
        }
        let server = try XCTUnwrap(started)
        try await wait { server.port != nil }
        let port = try XCTUnwrap(server.port)
        let access = PhoneMissionAccess.Schedule(scanner: { _, _ in AnyView(EmptyView()) }, channel: { binding, code in
            try NearbyScheduleViewer(binding: binding, code: code, loopback: port)
        })
        link = PhoneScheduleLink(host: "studio", access: access, check: { [phone] in $0 == "studio" && phone.available })
        XCTAssertTrue(mac.requests.isEmpty)
        try await link.open(XCTUnwrap(server.code), mission: phone.original, model: phone.page)
        try await wait { self.desk.step == .approvePreview }
        XCTAssertEqual(link.match, desk.match)
        XCTAssertEqual(desk.prompt, mac.draft)
        XCTAssertEqual(desk.match.count, 8)
        XCTAssertNil(desk.code)
        XCTAssertTrue(mac.requests.isEmpty)
    }

    func review() async throws -> MissionEditFlow.Offer {
        try await connect()
        desk.approve(.approveSave)
        XCTAssertTrue(mac.requests.isEmpty)
        desk.approve(.approvePreview)
        desk.approve(.approvePreview)
        try await phone.settle()
        guard case .review(let offer) = phone.page.chatEdit.phase else { throw VaporClientError.invalidResponse }
        XCTAssertEqual(mac.requests.count, 1)
        XCTAssertEqual(desk.step, .reviewing)
        XCTAssertEqual(offer.review.status, .paused)
        XCTAssertEqual(offer.review.cost, 375_000)
        XCTAssertEqual(offer.review.schedule.next, 4_102_444_800)
        XCTAssertEqual(NearbyMissionSchedule.interval(offer.review)?.after, "7200")
        XCTAssertTrue(MissionEditLabels.timing(offer.review).contains("Stays paused."))
        return offer
    }

    func askToSave() async throws {
        let offer = try await review()
        phone.page.saveEdit(offer, record: phone.original, source: link)
        phone.page.saveEdit(offer, record: phone.original, source: link)
        try await wait { self.desk.step == .approveSave }
        XCTAssertEqual(mac.requests.count, 1)
    }
}

private struct ReviewWindow: View {
    let desk: MissionScheduleDesk

    var body: some View {
        VStack(spacing: 0) {
            MissionPageView(journey: desk.model)
            if let mission = desk.model.current {
                VStack(alignment: .leading, spacing: 6) {
                    VaporHairline(subtle: true)
                    MissionEditPanel(mission: mission, source: desk.source, model: desk.model, back: {}, desk: desk)
                }
                .font(VaporFont.regular(12))
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                .padding(.horizontal, 12).padding(.bottom, 10)
            }
        }
        .foregroundStyle(VaporTheme.ink).background(VaporTheme.panelBg)
        .preferredColorScheme(.dark).environment(\.accessibilityEnabled, true)
    }
}

final class MissionScheduleConsentTests: XCTestCase {
    // spec[verify mission.edit.chat] spec[verify mission.edit.proposal] spec[verify mission.edit.metered+2]
    @MainActor func testApproveAnIntervalInTheMacPanelAtBothWidths() async throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let directory = ProcessInfo.processInfo.environment["VLINT_WALK_DIR"].map { URL(fileURLWithPath: $0) }
        for width in [320, 720] {
            let pair = try ReviewPair()
            defer { pair.close() }
            try await pair.connect()
            let desk = pair.desk
            let page = pair.mac.page
            let size = CGSize(width: CGFloat(width), height: 534)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            let root = NSHostingView(rootView: ReviewWindow(desk: desk))
            root.sizingOptions = []
            root.frame = NSRect(origin: .zero, size: size)
            root.appearance = NSAppearance(named: .darkAqua)
            root.wantsLayer = true
            window.contentView = root
            defer { window.contentView = nil }

            @MainActor func press(_ action: String, _ title: String, scrolled: Bool = false) async throws {
                try await Task.sleep(for: .milliseconds(80))
                root.layoutSubtreeIfNeeded()
                XCTAssertFalse(window.isVisible)
                if scrolled {
                    let scroll = try XCTUnwrap(page.editScroll.scrollView)
                    let end = try XCTUnwrap(scroll.documentView).bounds.maxY
                    page.editScroll.scrollTo(y: end, animated: false)
                    try await Task.sleep(for: .milliseconds(50))
                }
                let id = action == "check" ? "vapor.mission.edit.check" : "vapor.mission.schedule." + action
                let button = try SnapshotRenderer.element(in: root, id: id, text: title, inScroll: scrolled, enabled: true)
                if let directory {
                    let url = directory.appendingPathComponent("schedule-\(action)-\(width).png")
                    try SnapshotRenderer.writePNG(root, to: url, size: size)
                }
                XCTAssertEqual(button.accessibilityPerformPress?(), true)
            }

            try await press("preview", "Preview changes", scrolled: true)
            try await pair.phone.settle()
            guard case .review(let offer) = pair.phone.page.chatEdit.phase else { throw VaporClientError.invalidResponse }
            XCTAssertEqual(offer.review.cost, 375_000)
            XCTAssertEqual(page.current?.revision, 7)
            XCTAssertEqual(desk.step, .reviewing)
            pair.phone.page.saveEdit(offer, record: pair.phone.original, source: pair.link)
            try await pair.wait { desk.step == .approveSave && desk.deciding }
            XCTAssertEqual(pair.mac.requests.count, 1)
            try await press("save", "Save schedule", scrolled: true)
            try await pair.phone.settle()
            XCTAssertEqual(pair.phone.page.current?.brief.wake.everySecs, 7200)
            pair.link.close()
            try await pair.wait { desk.step == .finished && page.chatEdit.needsCheck }
            try await press("stop", "Done")
            try await press("check", "Check Mission")
            try await pair.mac.settle()
            XCTAssertEqual(page.current?.revision, 8)
            XCTAssertEqual(page.current?.brief.wake.everySecs, 7200)
            XCTAssertEqual(page.current?.status, .paused)
            XCTAssertEqual(page.chatEdit.message, "Saved. Helper used 0.375 fuel.")
            _ = try SnapshotRenderer.element(in: root, text: "Every 2 hours", inScroll: true)
            _ = try SnapshotRenderer.element(in: root, id: "vapor.mission.edit.chat", enabled: true,
                                             excluding: "vapor.mission.edit.check")
            if let directory {
                let url = directory.appendingPathComponent("schedule-current-\(width).png")
                try SnapshotRenderer.writePNG(root, to: url, size: size)
            }
            XCTAssertEqual(pair.mac.requests.compactMap { $0["action"] as? String }, ["preview", "apply"])
            XCTAssertTrue(pair.phone.requests.isEmpty)
        }
    }

    // spec[verify mission.edit.chat] spec[verify mission.edit.proposal] spec[verify mission.edit.metered+2]
    @MainActor func testTwoPeopleCheckOneIntervalAndReadExactlyWhatWasSaved() async throws {
        let pair = try ReviewPair()
        defer { pair.close() }
        try await pair.askToSave()
        pair.desk.approve(.approveSave)
        pair.desk.approve(.approveSave)
        try await pair.phone.settle()
        let phone = pair.phone.page
        XCTAssertEqual(pair.mac.requests.compactMap { $0["action"] as? String }, ["preview", "apply"])
        XCTAssertTrue(pair.phone.requests.isEmpty)
        XCTAssertEqual(phone.current?.revision, 8)
        XCTAssertEqual(phone.current?.status, .paused)
        XCTAssertEqual(phone.current?.brief.wake.everySecs, 7200)
        XCTAssertEqual(phone.current?.brief.wake.nextAtSecs, 4_102_444_800)
        XCTAssertEqual(phone.current?.balanceMicrofuel, 0)
        XCTAssertEqual(phone.chatDraft, "")
        XCTAssertEqual(phone.chatEdit.message, "Saved. Helper used 0.375 fuel.")
        pair.link.close()
        let mac = pair.mac.page
        XCTAssertTrue(mac.chatEdit.needsCheck)
        mac.checkEdit(pair.mac.original, source: pair.desk.source)
        try await pair.mac.settle()
        XCTAssertEqual(mac.current?.revision, 8)
        XCTAssertEqual(mac.current?.brief.wake.everySecs, 7200)
        XCTAssertEqual(pair.mac.requests.count, 2)
    }

    // spec[verify mission.edit.chat] spec[verify mission.edit.proposal]
    @MainActor func testBothApprovalsEndWithTheConnectionOrAccount() async throws {
        for askSave in [false, true] {
            for disconnect in [false, true] {
                let pair = try ReviewPair()
                defer { pair.close() }
                if askSave { try await pair.askToSave() } else { try await pair.connect() }
                let pending = pair.desk.step
                if disconnect {
                    pair.link.close()
                    try await pair.wait { pair.desk.step == .finished }
                    pair.desk.approve(pending)
                } else {
                    pair.account.owner = "different"
                    pair.desk.approve(pending)
                    try await pair.wait { pair.desk.step == .finished }
                }
                try await pair.phone.settle()
                XCTAssertEqual(pair.mac.requests.count, askSave ? 1 : 0)
                XCTAssertEqual(pair.phone.page.current?.revision, 7)
                XCTAssertFalse(pair.desk.deciding)
                XCTAssertEqual(pair.desk.prompt, "")
                XCTAssertNil(pair.desk.offer)
                XCTAssertEqual(pair.phone.page.chatDraft, pair.mac.draft)
            }
        }
    }

    // spec[verify mission.edit.proposal]
    @MainActor func testLostReceiptReadsTheChangedMissionWithoutResubmission() async throws {
        let pair = try ReviewPair()
        defer { pair.close() }
        pair.mac.loseReceipt = true
        try await pair.askToSave()
        pair.desk.approve(.approveSave)
        try await pair.phone.settle()
        let page = pair.phone.page
        XCTAssertTrue(page.chatEdit.needsCheck)
        XCTAssertTrue(pair.mac.page.chatEdit.needsCheck)
        XCTAssertEqual(page.chatDraft, pair.mac.draft)
        XCTAssertFalse(pair.link.connected)
        page.checkEdit(pair.phone.original, source: pair.link)
        try await pair.phone.settle()
        XCTAssertEqual(page.current?.revision, 8)
        XCTAssertEqual(page.current?.brief.wake.everySecs, 7200)
        XCTAssertTrue(page.chatEdit.message?.hasPrefix("The Mission changed.") == true)
        XCTAssertEqual(pair.mac.requests.count, 2)
    }

    @MainActor func testAnUnreviewedDefinitionCannotStandInForTheSavedInterval() async throws {
        let pair = try ReviewPair(reader: EditedMissionRead.self)
        defer { pair.close() }
        try await pair.askToSave()
        pair.desk.approve(.approveSave)
        try await pair.phone.settle()
        let page = pair.phone.page
        XCTAssertEqual(page.chatEdit.receipt, 8)
        XCTAssertTrue(page.chatEdit.needsCheck)
        XCTAssertEqual(page.current?.revision, 7)
        XCTAssertFalse(page.chatEdit.message?.hasPrefix("Saved.") == true)
        XCTAssertEqual(pair.mac.requests.count, 2)
    }

    @MainActor func testStaleOrWithdrawnPreviewCannotAskTheMacToSave() async throws {
        for refusal in [true, false] {
            let pair = try ReviewPair()
            defer { pair.close() }
            if refusal {
                pair.mac.result = "stale"
                try await pair.connect()
                pair.desk.approve(.approvePreview)
                try await pair.phone.settle()
                XCTAssertTrue(pair.phone.page.chatEdit.needsCheck)
                XCTAssertTrue(pair.phone.page.chatEdit.message?.contains("0.375") == true)
            } else {
                let offer = try await pair.review()
                pair.desk.close()
                try await pair.wait { !pair.link.connected }
                XCTAssertFalse(pair.phone.page.canSaveEdit(offer, record: pair.phone.original, source: pair.link))
                pair.phone.page.saveEdit(offer, record: pair.phone.original, source: pair.link)
            }
            XCTAssertEqual(pair.mac.requests.count, 1)
            XCTAssertEqual(pair.phone.page.chatDraft, pair.mac.draft)
        }
    }
}
#endif
