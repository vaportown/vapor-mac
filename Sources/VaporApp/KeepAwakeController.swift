// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Darwin
import Foundation
import IOKit.pwr_mgt
import Observation
import VaporMacCore

/// Idle-system and optional idle-display assertions for the lifetime of the normal menu bar app,
/// with an overlapping bounded handoff across update relaunches and automatic wake recovery.
@MainActor
@Observable
final class KeepAwakeController {
    private let defaults: UserDefaults?
    private let preferenceKey = "keepAwake"
    private let keepUnlockedPreferenceKey = "keepUnlocked"
    private let acquire: () -> IOPMAssertionID?
    private let acquireDisplay: () -> IOPMAssertionID?
    private let isAlive: (IOPMAssertionID) -> Bool
    private let startHandoff: (Bool) -> Void
    private let reclaimHandoff: () -> Void
    private let workspaceCenter: NotificationCenter
    private(set) var isEnabled: Bool
    private(set) var isKeepUnlockedEnabled: Bool
    private(set) var assertionID: IOPMAssertionID?
    private(set) var displayAssertionID: IOPMAssertionID?
    private var running = false
    private var handoffPrepared = false
    private var systemPoweringOff = false
    private var workspaceObservers: [NSObjectProtocol] = []

    init(
        defaults: UserDefaults?,
        handoffURL: URL? = nil,
        acquire: @escaping () -> IOPMAssertionID? = requestIdleSystemAssertion,
        acquireDisplay: @escaping () -> IOPMAssertionID? = requestIdleDisplayAssertion,
        isAlive: @escaping (IOPMAssertionID) -> Bool = isPowerAssertionAlive,
        startHandoff: ((Bool) -> Void)? = nil,
        reclaimHandoff: (() -> Void)? = nil,
        workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter
    ) {
        self.defaults = defaults
        self.acquire = acquire
        self.acquireDisplay = acquireDisplay
        self.isAlive = isAlive
        self.startHandoff = startHandoff ?? { keepUnlocked in
            guard let handoffURL else { return }
            _ = KeepAwakeHandoff.start(keepUnlocked: keepUnlocked, url: handoffURL)
        }
        self.reclaimHandoff = reclaimHandoff ?? {
            guard let handoffURL else { return }
            _ = KeepAwakeHandoff.reclaim(url: handoffURL)
        }
        self.workspaceCenter = workspaceCenter
        isEnabled = defaults?.object(forKey: preferenceKey) as? Bool ?? true
        isKeepUnlockedEnabled = defaults?.object(forKey: keepUnlockedPreferenceKey) as? Bool ?? false
    }

    isolated deinit {
        removeWorkspaceObservers()
        if let assertionID { IOPMAssertionRelease(assertionID) }
        if let displayAssertionID { IOPMAssertionRelease(displayAssertionID) }
    }

    func start() {
        running = true
        handoffPrepared = false
        systemPoweringOff = false
        installWorkspaceObservers()
        updateAssertion()
        // Acquire this process's assertions first, then release any relaunch bridge so
        // macOS never observes an unprotected gap in PreventUserIdleDisplaySleep.
        reclaimHandoff()
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        defaults?.set(enabled, forKey: preferenceKey)
        updateAssertion()
    }

    func setKeepUnlockedEnabled(_ enabled: Bool) {
        isKeepUnlockedEnabled = enabled
        defaults?.set(enabled, forKey: keepUnlockedPreferenceKey)
        updateAssertion()
    }

    /// Re-verifies held assertions and retries any dropped or unavailable ones.
    func refreshAssertions() {
        guard running && !systemPoweringOff else { return }
        if let id = assertionID, !isAlive(id) {
            assertionID = nil
        }
        if let id = displayAssertionID, !isAlive(id) {
            displayAssertionID = nil
        }
        updateAssertion()
    }

    /// Starts a bounded out-of-process assertion bridge before an update relaunch exits,
    /// keeping the display and system awake across the restart gap until the new app starts.
    func prepareForRelaunch() {
        guard running && isEnabled && !systemPoweringOff && !handoffPrepared else { return }
        startHandoff(isKeepUnlockedEnabled)
        handoffPrepared = true
    }

    /// Stops a prepared relaunch bridge if termination was cancelled before exit.
    func cancelRelaunchHandoff() {
        guard handoffPrepared else { return }
        handoffPrepared = false
        reclaimHandoff()
    }

    func handleSystemPowerOff() {
        systemPoweringOff = true
        cancelRelaunchHandoff()
        stop()
    }

    func stop() {
        removeWorkspaceObservers()
        running = false
        updateAssertion()
    }

    /// External quit Apple events (`kAEQuitApplication`) without a system logout, restart, or
    /// shutdown reason come from Sparkle's updater or scripted relaunches rather than a user's
    /// in-app Quit command. Bridging those prevents macOS ScreenSaverDaemon from locking an idle
    /// Mac during the restart gap.
    static func shouldBridgeTermination(appleEvent: NSAppleEventDescriptor?) -> Bool {
        guard let appleEvent,
              appleEvent.eventClass == AEEventClass(kCoreEventClass),
              appleEvent.eventID == AEEventID(kAEQuitApplication)
        else {
            return false
        }
        if let reason = appleEvent.paramDescriptor(forKeyword: AEKeyword(kAEQuitReason))?.typeCodeValue {
            let systemReasons: [OSType] = [
                OSType(kAELogOut),
                OSType(kAEReallyLogOut),
                OSType(kAERestart),
                OSType(kAEShutDown),
            ]
            if systemReasons.contains(reason) {
                return false
            }
        }
        return true
    }

    var isUnavailable: Bool { running && isEnabled && assertionID == nil }

    var isKeepUnlockedUnavailable: Bool {
        running && isEnabled && isKeepUnlockedEnabled && displayAssertionID == nil
    }

    var help: String {
        if isUnavailable {
            return "macOS could not keep this Mac awake. Turn Keep awake off and on to retry."
        }
        if isKeepUnlockedEnabled {
            return "Keep this Mac awake while Vapor runs."
        }
        return "Keep this Mac awake while Vapor runs. The display can sleep."
    }

    var keepUnlockedHelp: String {
        if isKeepUnlockedUnavailable {
            return "macOS could not keep the display on. Turn Keep unlocked off and on to retry."
        }
        return "Keep the display on while this Mac is idle. Your Mac can lock for other reasons."
    }

    private func installWorkspaceObservers() {
        guard workspaceObservers.isEmpty else { return }
        let refreshNames: [Notification.Name] = [
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification,
        ]
        for name in refreshNames {
            workspaceObservers.append(
                workspaceCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refreshAssertions() }
                }
            )
        }
        workspaceObservers.append(
            workspaceCenter.addObserver(
                forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleSystemPowerOff() }
            }
        )
    }

    private func removeWorkspaceObservers() {
        for observer in workspaceObservers {
            workspaceCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()
    }

    private func updateAssertion() {
        if running && isEnabled && !systemPoweringOff {
            if assertionID == nil {
                assertionID = acquire()
            }
        } else if let assertionID {
            IOPMAssertionRelease(assertionID)
            self.assertionID = nil
        }

        if running && isEnabled && isKeepUnlockedEnabled && !systemPoweringOff {
            if displayAssertionID == nil {
                displayAssertionID = acquireDisplay()
            }
        } else if let displayAssertionID {
            IOPMAssertionRelease(displayAssertionID)
            self.displayAssertionID = nil
        }
    }
}

/// Bounded detached `/usr/bin/caffeinate` handoff holding idle assertions across an app relaunch.
enum KeepAwakeHandoff {
    static let fileName = "keep-awake-handoff.json"
    /// Covers slow signed/notarized update swaps while always expiring quickly if no relaunch follows.
    static let defaultDurationSeconds = 90
    /// Bounded wait for `powerd` to observe `caffeinate`'s assertions before releasing Vapor's own.
    static let overlapWaitLimit: TimeInterval = 0.6
    private static let maxReceiptBytes = 4096

    struct Receipt: Codable, Equatable {
        var pid: Int32
        var startSec: Int64
        var startUsec: Int32
        var savedAt: Double
    }

    /// Beside the unsettled prompts' file, so renders, journeys, and tests get no handoff file.
    static func url(besidePendingDispatches pending: URL?) -> URL? {
        pending?.deletingLastPathComponent().appendingPathComponent(fileName)
    }

    @discardableResult
    static func start(
        keepUnlocked: Bool,
        durationSeconds: Int = defaultDurationSeconds,
        url: URL?,
        fileManager: FileManager = .default
    ) -> Receipt? {
        let clampedDuration = max(5, min(durationSeconds, 300))
        var args = ["/usr/bin/caffeinate", "-i"]
        if keepUnlocked {
            args.append("-d")
        }
        args.append(contentsOf: ["-t", String(clampedDuration)])

        guard let pid = spawnDetached(executable: "/usr/bin/caffeinate", arguments: args) else {
            return nil
        }

        // Wait briefly until powerd registers caffeinate's assertion(s) so there is zero
        // unprotected gap when Vapor releases its own assertions during termination.
        let deadline = Date().addingTimeInterval(overlapWaitLimit)
        while Date() < deadline {
            if processHoldsPowerAssertions(pid: pid, requireDisplay: keepUnlocked) {
                break
            }
            if kill(pid, 0) != 0 {
                return nil
            }
            Thread.sleep(forTimeInterval: 0.01)
        }

        guard let info = bsdProcessInfo(pid: pid), processComm(info) == "caffeinate" else {
            return nil
        }
        let receipt = Receipt(
            pid: pid,
            startSec: Int64(info.pbi_start_tvsec),
            startUsec: Int32(info.pbi_start_tvusec),
            savedAt: Date().timeIntervalSince1970
        )
        if let url, let data = try? JSONEncoder().encode(receipt) {
            try? SessionMarksFile.writePrivately(data, to: url, fileManager: fileManager)
        }
        return receipt
    }

    @discardableResult
    static func reclaim(url: URL?, fileManager: FileManager = .default) -> Bool {
        guard let url else { return false }
        var statInfo = stat()
        guard lstat(url.path, &statInfo) == 0 else { return false }
        // Remove the receipt in every case: a link itself, never what it points at.
        defer { if unlink(url.path) != 0 { rmdir(url.path) } }
        guard statInfo.st_mode & S_IFMT == S_IFREG,
              statInfo.st_uid == getuid(),
              statInfo.st_size <= off_t(maxReceiptBytes)
        else {
            return false
        }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard let data = try? handle.read(upToCount: maxReceiptBytes + 1),
              data.count <= maxReceiptBytes,
              let receipt = try? JSONDecoder().decode(Receipt.self, from: data)
        else {
            return false
        }
        return stop(receipt: receipt)
    }

    @discardableResult
    static func stop(receipt: Receipt) -> Bool {
        guard receipt.pid > 1,
              let info = bsdProcessInfo(pid: receipt.pid),
              info.pbi_uid == getuid(),
              Int64(info.pbi_start_tvsec) == receipt.startSec,
              Int32(info.pbi_start_tvusec) == receipt.startUsec,
              processComm(info) == "caffeinate"
        else {
            return false
        }
        guard kill(receipt.pid, SIGTERM) == 0 else { return false }
        // If this process spawned the handoff itself (e.g. a cancelled quit or test),
        // reap the child so it never lingers as a zombie.
        if info.pbi_ppid == UInt32(getpid()) {
            var status: Int32 = 0
            let deadline = Date().addingTimeInterval(0.5)
            while Date() < deadline {
                if waitpid(receipt.pid, &status, WNOHANG) != 0 {
                    break
                }
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        return true
    }

    private static func spawnDetached(executable: String, arguments: [String]) -> pid_t? {
        var fileActions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&fileActions) == 0 else { return nil }
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        _ = posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        _ = posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
        _ = posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)

        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else { return nil }
        defer { posix_spawnattr_destroy(&attr) }
        let flags = Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)
        _ = posix_spawnattr_setflags(&attr, flags)

        let cArgs = arguments.map { strdup($0) } + [nil]
        defer { for ptr in cArgs { free(ptr) } }
        let cEnv = [strdup("PATH=/usr/bin:/bin"), nil]
        defer { for ptr in cEnv { free(ptr) } }

        var pid: pid_t = 0
        let status = posix_spawn(&pid, executable, &fileActions, &attr, cArgs, cEnv)
        guard status == 0, pid > 0 else { return nil }
        return pid
    }

    private static func bsdProcessInfo(pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let actual = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        return actual == size ? info : nil
    }

    private static func processComm(_ info: proc_bsdinfo) -> String {
        withUnsafeBytes(of: info.pbi_comm) { raw in
            let bytes = raw.prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self)
        }
    }
}

private func isPowerAssertionAlive(_ id: IOPMAssertionID) -> Bool {
    IOPMAssertionCopyProperties(id)?.takeRetainedValue() != nil
}

private func processHoldsPowerAssertions(pid: pid_t, requireDisplay: Bool) -> Bool {
    var unmanaged: Unmanaged<CFDictionary>?
    guard IOPMCopyAssertionsByProcess(&unmanaged) == kIOReturnSuccess,
          let byProcess = unmanaged?.takeRetainedValue() as? [NSNumber: [[String: Any]]],
          let assertions = byProcess[NSNumber(value: pid)]
    else {
        return false
    }
    var hasSystem = false
    var hasDisplay = false
    for entry in assertions {
        guard let type = entry[kIOPMAssertionTypeKey as String] as? String else { continue }
        if type == kIOPMAssertionTypePreventUserIdleSystemSleep {
            hasSystem = true
        } else if type == kIOPMAssertionTypePreventUserIdleDisplaySleep {
            hasDisplay = true
        }
    }
    return hasSystem && (!requireDisplay || hasDisplay)
}

private func requestIdleSystemAssertion() -> IOPMAssertionID? {
    var id = IOPMAssertionID(0)
    let result = IOPMAssertionCreateWithName(
        kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
        IOPMAssertionLevel(kIOPMAssertionLevelOn),
        "Vapor Keep awake" as CFString,
        &id)
    return result == kIOReturnSuccess ? id : nil
}

private func requestIdleDisplayAssertion() -> IOPMAssertionID? {
    var id = IOPMAssertionID(0)
    let result = IOPMAssertionCreateWithName(
        kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
        IOPMAssertionLevel(kIOPMAssertionLevelOn),
        "Vapor Keep unlocked" as CFString,
        &id)
    return result == kIOReturnSuccess ? id : nil
}
