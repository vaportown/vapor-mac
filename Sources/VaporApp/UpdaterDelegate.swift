import AppKit
import Sparkle
import VaporMacCore

/// Sparkle's delegate for a menu bar app: scheduled update alerts arrive as a gentle reminder
/// in the panel instead of a window over whatever the person is doing, the beta channel is
/// opt-in.
@MainActor
final class UpdaterDelegate: NSObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    /// `defaults write town.vapor.mac vapor.updates.beta -bool true` adds the beta channel.
    nonisolated static let betaChannelKey = "vapor.updates.beta"

    private let store: PoolStore
    /// Holds an update's relaunch while a recording is open.
    private let gate: UpdateRecordingGate
    var onInstall: (() -> Void)?

    init(store: PoolStore, gate: UpdateRecordingGate) {
        self.store = store
        self.gate = gate
    }

    nonisolated func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                             untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        // Holds the relaunch while a recording is open.
        nonisolated(unsafe) let relaunch = installHandler
        return MainActor.assumeIsolated { gate.shouldPostpone(relaunch: relaunch) }
    }

    // MARK: - Channels

    nonisolated func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        UserDefaults.standard.bool(forKey: Self.betaChannelKey) ? ["beta"] : []
    }

    // MARK: - Gentle reminders

    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    /// Sparkle shows its own window only when the check happened as the app came forward.
    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        immediateFocus
    }

    nonisolated func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState
    ) {
        guard !handleShowingUpdate, !state.userInitiated else { return }
        let version = update.displayVersionString
        MainActor.assumeIsolated {
            store.showNotice(VaporNotice(
                tone: .info,
                message: "Vapor \(version) is available.",
                primaryAction: VaporNoticeAction(label: "Install update") { [weak self] in
                    self?.store.dismissNotice()
                    self?.onInstall?()
                }
            ))
        }
    }

    nonisolated func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        MainActor.assumeIsolated {
            if store.notice?.message.hasPrefix("Vapor ") == true, store.notice?.primaryAction?.label == "Install update" {
                store.dismissNotice()
            }
        }
    }
}
