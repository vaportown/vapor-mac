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
    private let release: (IOPMAssertionID) -> Void
    private let isAlive: (IOPMAssertionID) -> Bool
    private let startHandoff: (Bool) -> Bool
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
        release: @escaping (IOPMAssertionID) -> Void = releasePowerAssertion,
        isAlive: @escaping (IOPMAssertionID) -> Bool = isPowerAssertionAlive,
        startHandoff: ((Bool) -> Bool)? = nil,
        reclaimHandoff: (() -> Void)? = nil,
        workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter
    ) {
        self.defaults = defaults
        self.acquire = acquire
        self.acquireDisplay = acquireDisplay
        self.release = release
        self.isAlive = isAlive
        self.startHandoff = startHandoff ?? { keepUnlocked in
            guard let handoffURL else { return false }
            return KeepAwakeHandoff.start(keepUnlocked: keepUnlocked, url: handoffURL) != nil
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
        if let assertionID { release(assertionID) }
        if let displayAssertionID { release(displayAssertionID) }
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
        if !enabled {
            cancelRelaunchHandoff()
        }
        updateAssertion()
    }

    func setKeepUnlockedEnabled(_ enabled: Bool) {
        let changed = isKeepUnlockedEnabled != enabled
        isKeepUnlockedEnabled = enabled
        defaults?.set(enabled, forKey: keepUnlockedPreferenceKey)
        if changed {
            // Drop any previously prepared handoff so it cannot keep the display unlocked
            // after the toggle changed or carry stale flags into a later relaunch.
            cancelRelaunchHandoff()
        }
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
        if startHandoff(isKeepUnlockedEnabled) {
            handoffPrepared = true
        }
    }

    /// Stops a prepared relaunch bridge if termination was cancelled or an update aborted.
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

    nonisolated static func defaultSenderPID(_ appleEvent: NSAppleEventDescriptor) -> pid_t? {
        guard let descriptor = appleEvent.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr)) else {
            return nil
        }
        let pid = descriptor.int32Value
        return pid > 0 ? pid : nil
    }

    /// External quit Apple events (`kAEQuitApplication`) without a system logout, restart, or
    /// shutdown reason and not sent by interactive user shell apps (Dock, Command-Tab switcher,
    /// loginwindow, Activity Monitor, Finder, or SystemUIServer) come from updaters or scripted
    /// relaunches. Bridging those prevents macOS ScreenSaverDaemon from locking an idle Mac
    /// during the restart gap.
    static func shouldBridgeTermination(
        appleEvent: NSAppleEventDescriptor?,
        senderPID: (NSAppleEventDescriptor) -> pid_t? = defaultSenderPID,
        senderBundleIdentifier: (pid_t) -> String? = defaultSenderBundleIdentifier
    ) -> Bool {
        guard let appleEvent,
              appleEvent.eventClass == AEEventClass(kCoreEventClass),
              appleEvent.eventID == AEEventID(kAEQuitApplication)
        else {
            return false
        }
        let systemReasons: Set<OSType> = [
            OSType(kAELogOut),
            OSType(kAEReallyLogOut),
            OSType(kAERestart),
            OSType(kAEShutDown),
            OSType(kAEQuitAll),
            OSType(kAEShowRestartDialog),
            OSType(kAEShowShutdownDialog),
        ]
        for descriptor in [
            appleEvent.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason)),
            appleEvent.paramDescriptor(forKeyword: AEKeyword(kAEQuitReason)),
        ] {
            guard let descriptor else { continue }
            let enumCode = descriptor.enumCodeValue
            if enumCode != 0 && systemReasons.contains(enumCode) {
                return false
            }
            let typeCode = descriptor.typeCodeValue
            if typeCode != 0 && systemReasons.contains(typeCode) {
                return false
            }
        }
        if let pid = senderPID(appleEvent),
           pid > 0,
           let bundleID = senderBundleIdentifier(pid)?.lowercased()
        {
            let interactiveQuitSenders: Set<String> = [
                "com.apple.dock",
                "com.apple.loginwindow",
                "com.apple.activitymonitor",
                "com.apple.finder",
                "com.apple.systemuiserver",
            ]
            if interactiveQuitSenders.contains(bundleID) {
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
            release(assertionID)
            self.assertionID = nil
        }

        if running && isEnabled && isKeepUnlockedEnabled && !systemPoweringOff {
            if displayAssertionID == nil {
                displayAssertionID = acquireDisplay()
            }
        } else if let displayAssertionID {
            release(displayAssertionID)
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
        var startSec: UInt64
        var startUsec: UInt64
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

        // Wait briefly on a monotonic clock until powerd registers caffeinate's assertion(s)
        // so there is zero unprotected gap when Vapor releases its own assertions during exit.
        let deadlineNs = monotonicNowNs() + UInt64(overlapWaitLimit * 1_000_000_000)
        while monotonicNowNs() < deadlineNs {
            if processHoldsPowerAssertions(pid: pid, requireDisplay: keepUnlocked) {
                break
            }
            var status: Int32 = 0
            if waitpid(pid, &status, WNOHANG) != 0 {
                return nil
            }
            Thread.sleep(forTimeInterval: 0.01)
        }

        var status: Int32 = 0
        if waitpid(pid, &status, WNOHANG) != 0 {
            return nil
        }
        guard let info = bsdProcessInfo(pid: pid),
              info.pbi_status != UInt32(SZOMB),
              processComm(info) == "caffeinate"
        else {
            terminateAndReapOwnedChild(pid: pid)
            return nil
        }
        let receipt = Receipt(
            pid: pid,
            startSec: info.pbi_start_tvsec,
            startUsec: info.pbi_start_tvusec,
            savedAt: Date().timeIntervalSince1970
        )
        if let url {
            do {
                let data = try JSONEncoder().encode(receipt)
                try SessionMarksFile.writePrivately(data, to: url, fileManager: fileManager)
            } catch {
                // Never leave an un-reclaimable caffeinate process behind when the receipt cannot
                // be recorded for the relaunched app.
                terminateAndReapOwnedChild(pid: pid)
                return nil
            }
        }
        return receipt
    }

    @discardableResult
    static func reclaim(url: URL?) -> Bool {
        guard let url else { return false }
        var statInfo = stat()
        guard lstat(url.path, &statInfo) == 0 else { return false }
        // Remove the receipt in every case: a link itself, never what it points at.
        defer { if unlink(url.path) != 0 { rmdir(url.path) } }
        guard statInfo.st_mode & S_IFMT == S_IFREG,
              statInfo.st_uid == getuid(),
              statInfo.st_size >= 0,
              statInfo.st_size <= off_t(maxReceiptBytes)
        else {
            return false
        }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return false }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var fdStat = stat()
        guard fstat(fd, &fdStat) == 0,
              fdStat.st_mode & S_IFMT == S_IFREG,
              fdStat.st_uid == getuid(),
              fdStat.st_size >= 0,
              fdStat.st_size <= off_t(maxReceiptBytes)
        else {
            return false
        }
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
              info.pbi_status != UInt32(SZOMB),
              info.pbi_uid == getuid(),
              info.pbi_start_tvsec == receipt.startSec,
              info.pbi_start_tvusec == receipt.startUsec,
              processComm(info) == "caffeinate"
        else {
            return false
        }
        guard kill(receipt.pid, SIGTERM) == 0 else { return false }
        // If this process spawned the handoff itself (e.g. a cancelled quit or test),
        // reap the child so it never lingers as a zombie.
        if info.pbi_ppid == UInt32(getpid()) {
            reapOwnedChild(pid: receipt.pid)
        }
        return true
    }

    private static func terminateAndReapOwnedChild(pid: pid_t) {
        _ = kill(pid, SIGTERM)
        reapOwnedChild(pid: pid)
    }

    private static func reapOwnedChild(pid: pid_t) {
        var status: Int32 = 0
        let deadlineNs = monotonicNowNs() + 500_000_000
        while monotonicNowNs() < deadlineNs {
            if waitpid(pid, &status, WNOHANG) != 0 {
                break
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
    }

    private static func monotonicNowNs() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    }

    private static func spawnDetached(executable: String, arguments: [String]) -> pid_t? {
        var fileActions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&fileActions) == 0 else { return nil }
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        guard posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0
        else {
            return nil
        }

        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else { return nil }
        defer { posix_spawnattr_destroy(&attr) }

        var defaultSignals = sigset_t()
        var emptyMask = sigset_t()
        sigfillset(&defaultSignals)
        sigemptyset(&emptyMask)
        let flags = Int16(
            POSIX_SPAWN_SETSID
                | POSIX_SPAWN_CLOEXEC_DEFAULT
                | POSIX_SPAWN_SETSIGDEF
                | POSIX_SPAWN_SETSIGMASK
        )
        guard posix_spawnattr_setsigdefault(&attr, &defaultSignals) == 0,
              posix_spawnattr_setsigmask(&attr, &emptyMask) == 0,
              posix_spawnattr_setflags(&attr, flags) == 0
        else {
            return nil
        }

        var rawArgs: [UnsafeMutablePointer<CChar>?] = []
        rawArgs.reserveCapacity(arguments.count + 1)
        defer { for ptr in rawArgs { free(ptr) } }
        for arg in arguments {
            guard let dup = strdup(arg) else { return nil }
            rawArgs.append(dup)
        }
        rawArgs.append(nil)

        guard let pathEnv = strdup("PATH=/usr/bin:/bin") else { return nil }
        var rawEnv: [UnsafeMutablePointer<CChar>?] = [pathEnv, nil]
        defer { for ptr in rawEnv { free(ptr) } }

        var pid: pid_t = 0
        let status = posix_spawn(&pid, executable, &fileActions, &attr, &rawArgs, &rawEnv)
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

private func defaultSenderBundleIdentifier(_ pid: pid_t) -> String? {
    NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
}

private func releasePowerAssertion(_ id: IOPMAssertionID) {
    IOPMAssertionRelease(id)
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
