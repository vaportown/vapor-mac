// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporApp

/// An update's relaunch waits while dictation would lose words, says so, keeps the draft, and
/// asks again after the limit instead of relaunching under the person.
@MainActor
final class UpdateRecordingGateTests: XCTestCase {
    // spec[verify telemetry.event.enumerated]
    func testSparkleRequiresOneMatchingInstallAndRelaunch() throws {
        let name = "sparkle-receipt-tests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        func consume() -> String {
            SparkleReceipt.consume(version: "0.14.2", build: "12", defaults: defaults).rawValue
        }
        XCTAssertEqual(consume(), "unknown")
        for (version, build) in [("0.14.2", "13"), ("0.14.1", "12"), ("unexpected", "12")] {
            SparkleReceipt.installing(version: version, build: build, defaults: defaults)
            XCTAssertEqual(consume(), "unknown")
        }
        SparkleReceipt.installing(version: "0.14.2", build: "12", defaults: defaults)
        SparkleReceipt.clear(defaults: defaults)
        XCTAssertEqual(consume(), "unknown")
        SparkleReceipt.installing(version: "0.14.2", build: "12", defaults: defaults)
        XCTAssertEqual(consume(), "sparkle")
        XCTAssertEqual(consume(), "unknown")
        let started = Date(timeIntervalSince1970: 1_765_000_000)
        for (elapsed, expected) in [(-1.0, "unknown"), (0.0, "sparkle"), (604_800.0, "sparkle"), (604_801.0, "unknown")] {
            SparkleReceipt.installing(version: "0.14.2", build: "12", defaults: defaults, now: started)
            let method = SparkleReceipt.consume(version: "0.14.2", build: "12", defaults: defaults,
                                                now: started.addingTimeInterval(elapsed))
            XCTAssertEqual(method.rawValue, expected)
        }
    }

    /// A timer the test fires by hand.
    private final class Timers {
        var armed: [(delay: TimeInterval, body: @MainActor () -> Void, cancelled: Bool)] = []
        var live: [Int] { armed.indices.filter { !armed[$0].cancelled } }
        lazy var schedule: UpdateRecordingGate.Schedule = { [unowned self] delay, body in
            self.armed.append((delay, body, false))
            let index = self.armed.count - 1
            return { [unowned self] in self.armed[index].cancelled = true }
        }
        @MainActor func fireLive() {
            for index in live { armed[index].cancelled = true; armed[index].body() }
        }
    }

    // XCTest makes a new instance for each test, so each test gets its own timers and gate.
    private let timers = Timers()
    private var events: [String] = []
    private lazy var gate: UpdateRecordingGate = {
        let gate = UpdateRecordingGate(schedule: timers.schedule)
        gate.beforeRelaunch = { [unowned self] in events.append("keep draft") }
        gate.onHoldChange = { [unowned self] in events.append($0 ? "held" : "released") }
        gate.onAskAgain = { [unowned self] in events.append("ask again") }
        return gate
    }()

    private func relaunch() { events.append("relaunch") }

    func testWithNoDictationTheRelaunchGoesAheadWithTheDraftKept() {
        XCTAssertFalse(gate.shouldPostpone { [unowned self] in relaunch() })
        XCTAssertEqual(events, ["keep draft"], "Sparkle relaunches at once; the draft is kept first")
        XCTAssertTrue(timers.armed.isEmpty)
    }

    func testARelaunchWaitsForDictationToLetGoAndSaysSo() {
        gate.dictationActiveChanged(true)
        XCTAssertTrue(gate.shouldPostpone { [unowned self] in relaunch() })
        XCTAssertTrue(gate.isHoldingAnUpdate)
        XCTAssertEqual(events, ["held"])
        gate.dictationActiveChanged(true)
        XCTAssertEqual(events, ["held"])
        gate.dictationActiveChanged(false)
        XCTAssertEqual(events, ["held", "released", "keep draft", "relaunch"])
        XCTAssertFalse(gate.isHoldingAnUpdate)
        XCTAssertTrue(timers.live.isEmpty, "the limit is cancelled with the hold")
        gate.dictationActiveChanged(false)
        XCTAssertEqual(events.filter { $0 == "relaunch" }.count, 1, "the held relaunch runs once")
    }

    func testFinishingDictationCannotDiscardAnOfflineDraft() {
        let chat = OnDeviceChat()
        gate.localChat = chat
        gate.dictationActiveChanged(true)
        XCTAssertTrue(gate.shouldPostpone { [unowned self] in relaunch() })
        chat.draft = "Unsent local question"
        gate.dictationActiveChanged(false)
        XCTAssertTrue(gate.isHoldingAnUpdate)
        XCTAssertTrue(gate.isChatActive)
        XCTAssertFalse(events.contains("relaunch"))
        let message = UpdateHoldNotices.held(for: gate.heldWork) {}
        XCTAssertTrue(UpdateHoldNotices.isUpdateHoldNotice(message))
        XCTAssertFalse(message.message.contains(chat.draft))
        gate.dictationActiveChanged(true)
        XCTAssertEqual(gate.heldWork, .chatAndDictation)
        let both = UpdateHoldNotices.held(for: gate.heldWork) {}
        XCTAssertEqual(both.message, UpdateRecordingGate.combinedMessage)
        XCTAssertTrue(UpdateHoldNotices.isUpdateHoldNotice(both))
        timers.fireLive()
        XCTAssertTrue(gate.isAskingAgain)
        gate.dictationActiveChanged(false)
        XCTAssertEqual(events.suffix(2), ["ask again", "ask again"])
        XCTAssertEqual(gate.heldWork, .chat)
        let reminder = UpdateHoldNotices.askAgain(for: gate.heldWork, relaunchNow: gate.relaunchNow, keepWaiting: gate.keepWaiting)
        XCTAssertEqual(reminder.message, UpdateRecordingGate.chatMessage)
        reminder.secondaryAction?.perform()
        XCTAssertTrue(gate.isHoldingAnUpdate)
        reminder.primaryAction?.perform()
        XCTAssertFalse(gate.isHoldingAnUpdate)
        XCTAssertEqual(events.suffix(3), ["released", "keep draft", "relaunch"])
    }

    func testThePanelSaysTheRelaunchWaitsForDictation() {
        XCTAssertEqual(UpdateRecordingGate.heldMessage, "Vapor will relaunch when dictation finishes.")
        var relaunched = false
        let notice = UpdateHoldNotices.held { relaunched = true }
        XCTAssertEqual(notice.message, UpdateRecordingGate.heldMessage)
        XCTAssertTrue(UpdateHoldNotices.isUpdateHoldNotice(notice))
        notice.primaryAction?.perform()
        XCTAssertTrue(relaunched)
        XCTAssertFalse(UpdateHoldNotices.isUpdateHoldNotice(VaporNotice(tone: .info, message: "Other")))
    }

    func testAfterThirtyMinutesThePersonIsAskedAgainNotRelaunched() {
        gate.dictationActiveChanged(true)
        XCTAssertTrue(gate.shouldPostpone { [unowned self] in relaunch() })
        XCTAssertEqual(timers.live.count, 1)
        XCTAssertEqual(timers.armed[0].delay, 30 * 60)
        timers.fireLive()
        XCTAssertEqual(events, ["held", "ask again"])
        XCTAssertTrue(gate.isAskingAgain)
        XCTAssertTrue(gate.isHoldingAnUpdate, "the relaunch still waits for an answer")

        gate.keepWaiting()
        XCTAssertFalse(gate.isAskingAgain)
        XCTAssertEqual(timers.live.count, 1, "keeping waiting asks again after another limit")
        timers.fireLive()
        XCTAssertEqual(events, ["held", "ask again", "held", "ask again"])

        gate.relaunchNow()
        XCTAssertEqual(events.suffix(3), ["released", "keep draft", "relaunch"])
        XCTAssertFalse(gate.isHoldingAnUpdate)
    }

    func testTheAskNoticeOffersBothAnswers() {
        var answers: [String] = []
        let notice = UpdateHoldNotices.askAgain(relaunchNow: { answers.append("now") }, keepWaiting: { answers.append("wait") })
        XCTAssertEqual(notice.message, UpdateRecordingGate.askAgainMessage)
        XCTAssertEqual(notice.primaryAction?.label, "Relaunch Now")
        XCTAssertEqual(notice.secondaryAction?.label, "Keep Waiting")
        notice.primaryAction?.perform()
        notice.secondaryAction?.perform()
        XCTAssertEqual(answers, ["now", "wait"])
    }

    func testDictationEndingWhileAskingRelaunchesOnce() {
        gate.dictationActiveChanged(true)
        XCTAssertTrue(gate.shouldPostpone { [unowned self] in relaunch() })
        timers.fireLive()
        gate.dictationActiveChanged(false)
        gate.relaunchNow()
        gate.keepWaiting()
        XCTAssertEqual(events, ["held", "ask again", "released", "keep draft", "relaunch"])
    }

    private func draftFolder() -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("relaunch-draft-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    private let written = Date(timeIntervalSince1970: 1_800_000_000)

    func testADraftFromTheBuildBeforeComesBackOnceWithinTenMinutes() throws {
        let folder = draftFolder()
        let url = try XCTUnwrap(RelaunchDraft.url(besidePendingDispatches: folder.appendingPathComponent("pending-dispatches.json")))
        XCTAssertEqual(url.lastPathComponent, "relaunch-draft.txt")
        XCTAssertNil(RelaunchDraft.url(besidePendingDispatches: nil), "no prompts file, no draft file")
        XCTAssertEqual(RelaunchDraft.take(from: url, build: "8", now: written), .missing)
        try RelaunchDraft.save("dictated words", build: "7", now: written, to: url)
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        XCTAssertEqual(RelaunchDraft.take(from: url, build: "8", now: written.addingTimeInterval(9 * 60)), .restored("dictated words", buildChanged: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(RelaunchDraft.take(from: url, build: "8", now: written), .missing, "it comes back once")
        try RelaunchDraft.save("", build: "7", now: written, to: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testAnOlderUpdateSnapshotCannotReplaceNewerWritingOrAConfirmedClear() throws {
        let url = draftFolder().appendingPathComponent(RelaunchDraft.fileName)
        for current in ["", "newer writing"] {
            try RelaunchDraft.save("old writing", build: "7", now: written, to: url)
            XCTAssertEqual(RelaunchDraft.take(from: url, build: "8", now: written, currentText: current), .discarded)
            try RelaunchDraft.save("old writing", build: "7", now: written, to: url, sourceText: "old source")
            XCTAssertEqual(RelaunchDraft.take(from: url, build: "8", now: written, currentText: current), .discarded)
        }
    }

    /// The install failed and the same build came back: the words still do.
    func testADraftFromTheSameBuildWithinTenMinutesIsRestored() throws {
        let url = draftFolder().appendingPathComponent(RelaunchDraft.fileName)
        try RelaunchDraft.save("words", build: "7", now: written, to: url)
        XCTAssertEqual(RelaunchDraft.take(from: url, build: "7", now: written.addingTimeInterval(5)),
                       .restored("words", buildChanged: false))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testAnOldOrFutureDraftIsRemovedNotRestored() throws {
        let url = draftFolder().appendingPathComponent(RelaunchDraft.fileName)
        for build in ["7", "8"] {
            for now in [written.addingTimeInterval(10 * 60 + 1), written.addingTimeInterval(-60)] {
                try RelaunchDraft.save("words", build: "7", now: written, to: url)
                XCTAssertEqual(RelaunchDraft.take(from: url, build: build, now: now), .discarded, "build \(build) at \(now)")
                XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            }
        }
    }

    func testAnUnreadableDraftIsRemoved() throws {
        let folder = draftFolder()
        let url = folder.appendingPathComponent(RelaunchDraft.fileName)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("not a draft".utf8).write(to: url)
        XCTAssertEqual(RelaunchDraft.take(from: url, build: "8", now: written), .discarded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testALinkADirectoryOrAnOversizedFileIsRefusedAndRemoved() throws {
        let folder = draftFolder()
        let url = folder.appendingPathComponent(RelaunchDraft.fileName)
        let target = folder.appendingPathComponent("elsewhere.txt")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try RelaunchDraft.save("words", build: "7", now: written, to: target)

        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        XCTAssertEqual(RelaunchDraft.take(from: url, build: "8", now: written), .refused)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path), "the link is removed, not what it points at")

        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        XCTAssertEqual(RelaunchDraft.take(from: url, build: "8", now: written), .refused)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        try Data(count: RelaunchDraft.maxBytes + 1).write(to: url)
        XCTAssertEqual(RelaunchDraft.take(from: url, build: "8", now: written), .refused)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
}
