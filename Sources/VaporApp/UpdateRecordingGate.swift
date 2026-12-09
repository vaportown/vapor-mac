import Foundation
import Sparkle

/// Updates wait while dictation would lose words. Sparkle installs an update by relaunching
/// the app, and a relaunch ends a recording that is listening or still turning its last words
/// into text, and loses words not yet in the draft. So the relaunch the person asked for waits
/// until the store says dictation has let go: listening, working, inserting, and the send that
/// follows a spoken send are over. A paused dictation does not hold it: its words are in the
/// draft, and the draft is kept across the relaunch (`beforeRelaunch`).
///
/// The wait is bounded. After `holdLimit` the person is asked again, never relaunched under
/// them. Sparkle also installs a downloaded update when the app quits, without asking this
/// gate, so a relaunch that keeps waiting delays the update at most until the next quit.
@MainActor
final class UpdateRecordingGate {
    static let holdLimit: TimeInterval = 30 * 60
    static let heldMessage = "Vapor will relaunch when dictation finishes."
    static let askAgainMessage = "Dictation has kept the update waiting for 30 minutes. Relaunch Vapor now to finish it?"

    /// Runs `body` after `delay` on the main actor; the returned closure cancels it.
    typealias Schedule = (TimeInterval, @escaping @MainActor () -> Void) -> () -> Void

    private var pendingRelaunch: (() -> Void)?
    private var cancelLimit: (() -> Void)?
    private let holdLimit: TimeInterval
    private let schedule: Schedule
    private(set) var isDictationActive = false
    /// True once the limit passed and the person was asked again.
    private(set) var isAskingAgain = false

    /// Keeps what the person was writing, just before any update relaunch.
    var beforeRelaunch: () -> Void = {}
    /// True while a relaunch waits, so the app can say so; false when it ends.
    var onHoldChange: (Bool) -> Void = { _ in }
    /// The limit passed: ask the person whether to relaunch now or keep waiting.
    var onAskAgain: () -> Void = {}

    init(holdLimit: TimeInterval = UpdateRecordingGate.holdLimit, schedule: @escaping Schedule = UpdateRecordingGate.mainQueue) {
        self.holdLimit = holdLimit
        self.schedule = schedule
    }

    /// Whether an install is waiting for dictation.
    var isHoldingAnUpdate: Bool { pendingRelaunch != nil }

    /// Sparkle asks before it relaunches. True postpones; `relaunch` then runs when dictation
    /// lets go, or when the person says to.
    func shouldPostpone(relaunch: @escaping () -> Void) -> Bool {
        guard isDictationActive else {
            beforeRelaunch()
            return false
        }
        pendingRelaunch = relaunch
        isAskingAgain = false
        armLimit()
        onHoldChange(true)
        return true
    }

    /// The store says whether dictation holds the relaunch. It reports false only once the
    /// words are in the draft and any send they asked for has been made.
    func dictationActiveChanged(_ active: Bool) {
        isDictationActive = active
        guard !active, pendingRelaunch != nil else { return }
        relaunchNow()
    }

    /// The person chose to relaunch now, or dictation let go.
    func relaunchNow() {
        guard let relaunch = pendingRelaunch else { return }
        pendingRelaunch = nil
        isAskingAgain = false
        cancelLimit?()
        cancelLimit = nil
        onHoldChange(false)
        beforeRelaunch()
        relaunch()
    }

    /// The person chose to keep waiting: the relaunch still waits for dictation, and they are
    /// asked again after another `holdLimit`.
    func keepWaiting() {
        guard pendingRelaunch != nil else { return }
        isAskingAgain = false
        armLimit()
        onHoldChange(true)
    }

    private func armLimit() {
        cancelLimit?()
        cancelLimit = schedule(holdLimit) { [weak self] in self?.limitReached() }
    }

    private func limitReached() {
        cancelLimit = nil
        guard pendingRelaunch != nil else { return }
        isAskingAgain = true
        onAskAgain()
    }

    static let mainQueue: Schedule = { delay, body in
        let item = DispatchWorkItem { MainActor.assumeIsolated { body() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        return { item.cancel() }
    }
}

/// The updater's delegate: it only asks the gate.
@MainActor
final class RecordingAwareUpdaterDelegate: NSObject, SPUUpdaterDelegate {
    let gate: UpdateRecordingGate

    init(gate: UpdateRecordingGate) {
        self.gate = gate
    }

    nonisolated func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                             untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        nonisolated(unsafe) let relaunch = installHandler
        return MainActor.assumeIsolated { gate.shouldPostpone(relaunch: relaunch) }
    }
}

/// What the panel says while an update's relaunch waits for dictation.
@MainActor
enum UpdateHoldNotices {
    static let relaunchNowLabel = "Relaunch Now"
    static let keepWaitingLabel = "Keep Waiting"

    static func held(relaunchNow: @escaping @MainActor () -> Void) -> VaporNotice {
        VaporNotice(tone: .info, message: UpdateRecordingGate.heldMessage,
                    primaryAction: VaporNoticeAction(label: relaunchNowLabel, perform: relaunchNow))
    }

    static func askAgain(relaunchNow: @escaping @MainActor () -> Void,
                         keepWaiting: @escaping @MainActor () -> Void) -> VaporNotice {
        VaporNotice(tone: .info, message: UpdateRecordingGate.askAgainMessage,
                    primaryAction: VaporNoticeAction(label: relaunchNowLabel, perform: relaunchNow),
                    secondaryAction: VaporNoticeAction(label: keepWaitingLabel, perform: keepWaiting))
    }

    static func isUpdateHoldNotice(_ notice: VaporNotice?) -> Bool {
        notice?.message == UpdateRecordingGate.heldMessage || notice?.message == UpdateRecordingGate.askAgainMessage
    }
}
