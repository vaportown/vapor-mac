import XCTest
@testable import VaporApp

/// An update's relaunch waits while dictation would lose words, says so, keeps the draft, and
/// asks again after the limit instead of relaunching under the person.
@MainActor
final class UpdateRecordingGateTests: XCTestCase {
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

    func testTheDraftFileComesBackOnce() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("relaunch-draft-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try XCTUnwrap(RelaunchDraft.url(besidePendingDispatches: folder.appendingPathComponent("pending-dispatches.json")))
        XCTAssertEqual(url.lastPathComponent, "relaunch-draft.txt")
        XCTAssertNil(RelaunchDraft.url(besidePendingDispatches: nil), "no prompts file, no draft file")
        try RelaunchDraft.save("dictated words", to: url)
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        XCTAssertEqual(RelaunchDraft.take(from: url), "dictated words")
        XCTAssertNil(RelaunchDraft.take(from: url))
        try RelaunchDraft.save("", to: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
}
