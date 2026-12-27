// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Sparkle
import VaporMacCore
import VaporUI

/// A downloaded archive does not identify an installer. Match Sparkle's
/// installation callback to the exact version and build on the next launch.
/// The marker is local, consumed once, and contains no device or account data.
enum SparkleReceipt {
    private static let receiptKey = "vapor.telemetry.sparkle.pending"

    static func installing(version: String, build: String, defaults: UserDefaults = .standard, now: Date = Date()) {
        clear(defaults: defaults)
        guard version.utf8.count <= 64, build.utf8.count <= 16,
              CompanionVersion.components(version)?.count == 3,
              version.allSatisfy({ $0 == "." || $0.isASCII && $0.isNumber }),
              !build.isEmpty, build.allSatisfy({ $0.isASCII && $0.isNumber }) else { return }
        defaults.set([version, build, String(now.timeIntervalSince1970)], forKey: Self.receiptKey)
    }

    static func clear(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: Self.receiptKey)
    }

    static func consume(version: String = VaporMacVersion.current, build: String = VaporMacVersion.buildNumber,
                        defaults: UserDefaults = .standard, now: Date = Date()) -> TelemetryInstallMethod {
        defer { clear(defaults: defaults) }
        guard let receipt = defaults.stringArray(forKey: Self.receiptKey),
              receipt.count == 3, receipt[0] == version, receipt[1] == build,
              let started = Double(receipt[2]), started.isFinite,
              (0...TelemetryClient.maxAge).contains(now.timeIntervalSince1970 - started) else { return .unknown }
        return .sparkle
    }
}

/// Sparkle's delegate for a menu bar app: scheduled update alerts arrive as a gentle reminder
/// in the panel instead of a window over whatever the person is doing, the beta channel is
/// opt-in, and each check is counted as `update_checked`.
@MainActor
final class UpdaterDelegate: NSObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    /// `defaults write town.vapor.mac vapor.updates.beta -bool true` adds the beta channel.
    nonisolated static let betaChannelKey = "vapor.updates.beta"

    private let store: PoolStore
    /// Holds an update's relaunch while a recording is open.
    private let gate: UpdateRecordingGate
    var onInstall: (() -> Void)?
    var onWillRelaunch: (() -> Void)?
    var onUpdateAborted: (() -> Void)?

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

    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        let version = item.displayVersionString
        let build = item.versionString
        MainActor.assumeIsolated {
            guard let status = TelemetryController.shared.status, status.block == nil else { return }
            SparkleReceipt.installing(version: version, build: build)
        }
    }

    nonisolated func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        MainActor.assumeIsolated { onWillRelaunch?() }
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

    // MARK: - update_checked

    nonisolated func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        MainActor.assumeIsolated { TelemetryController.shared.record(.updateChecked(.available)) }
    }

    nonisolated func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        MainActor.assumeIsolated { TelemetryController.shared.record(.updateChecked(.current)) }
    }

    nonisolated func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        let error = error as NSError
        MainActor.assumeIsolated {
            SparkleReceipt.clear()
            onUpdateAborted?()
            // 1001 is "no update"; 4007 is the person cancelling. Fetch and download failures count.
            guard error.domain == SUSparkleErrorDomain, (1000..<3000).contains(error.code), error.code != 1001 else { return }
            TelemetryController.shared.record(.updateChecked(.error))
        }
    }

    nonisolated func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        guard error != nil else { return }
        MainActor.assumeIsolated {
            SparkleReceipt.clear()
            onUpdateAborted?()
        }
    }
}
