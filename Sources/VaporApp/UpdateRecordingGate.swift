import Foundation
import Sparkle

/// Updates wait while a recording is open. Sparkle installs an update by relaunching the app,
/// and a relaunch ends the recording (and, once recordings run in the speech service, the
/// service with it). So the relaunch is postponed until the recording closes, and then Sparkle
/// installs as it would have.
@MainActor
final class UpdateRecordingGate {
    private var pendingRelaunch: (() -> Void)?
    private(set) var isRecordingOpen = false

    /// Whether an install is waiting for the recording to close.
    var isHoldingAnUpdate: Bool { pendingRelaunch != nil }

    /// Sparkle asks before it relaunches. True postpones; `relaunch` then runs when the
    /// recording closes.
    func shouldPostpone(relaunch: @escaping () -> Void) -> Bool {
        guard isRecordingOpen else { return false }
        pendingRelaunch = relaunch
        return true
    }

    func recordingOpenChanged(_ open: Bool) {
        isRecordingOpen = open
        guard !open, let relaunch = pendingRelaunch else { return }
        pendingRelaunch = nil
        relaunch()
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
