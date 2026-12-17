// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import AVFoundation
import Carbon
import Foundation
import ServiceManagement
import UserNotifications
import VaporMacCore

/// Reads and requests the macOS permissions Vapor uses. While the welcome window is open
/// it polls once a second, so a change made in System Settings shows up right away;
/// elsewhere it reads once when asked.
@MainActor
@Observable
final class PermissionCenter {
    static let shared = PermissionCenter()

    private(set) var statuses: [PermissionKind: PermissionStatus] = [:]
    private(set) var requesting: Set<PermissionKind> = []
    @ObservationIgnored private var isWatching = false
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var activationObserver: NSObjectProtocol?
    @ObservationIgnored private(set) var reads: [PermissionKind: Task<Void, Never>] = [:]
    @ObservationIgnored private var pendingRefresh: Set<PermissionKind> = []
    private let microphone: @Sendable () -> PermissionStatus
    private let loginItem: @Sendable () -> PermissionStatus
    private let changeLogin: @Sendable (Bool) throws -> Void
    private(set) var loginTarget: Bool?
    private(set) var loginIssue: String?
    var canChangeLogin: Bool {
        guard !waiting(.loginItem), !requesting.contains(.loginItem) else { return false }
        switch status(.loginItem) {
        case .notDetermined, .granted: return true
        default: return false
        }
    }
    var loginSwitchOn: Bool { loginTarget ?? status(.loginItem).isGranted }
    @ObservationIgnored var loginDelays: [Duration] = [.milliseconds(150), .milliseconds(350), .seconds(1)]

    init(microphone: @escaping @Sendable () -> PermissionStatus = PermissionCenter.microphoneStatus,
         loginItem: @escaping @Sendable () -> PermissionStatus = PermissionCenter.loginItemStatus,
         changeLogin: @escaping @Sendable (Bool) throws -> Void = PermissionCenter.changeLoginItem) {
        self.microphone = microphone
        self.loginItem = loginItem
        self.changeLogin = changeLogin
    }

    /// Fixed statuses for offscreen snapshots, which must not read this Mac's settings.
    @ObservationIgnored private var frozen = false
    /// macOS answers about Automation only while Rex runs; this keeps its last answer.
    private static let automationKey = "vapor.permissions.automation"

    func status(_ kind: PermissionKind) -> PermissionStatus { statuses[kind] ?? .notDetermined }

    func startWatching() {
        guard !isWatching else { return }
        isWatching = true
        refreshAfterActivation()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        // Coming back from System Settings is when things change.
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshAfterActivation() }
        }
    }

    func stopWatching() {
        guard isWatching else { return }
        isWatching = false
        timer?.invalidate()
        timer = nil
        if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) }
        activationObserver = nil
    }

    func freeze(_ fixed: [PermissionKind: PermissionStatus]) {
        frozen = true
        stopWatching()
        for read in reads.values { read.cancel() }
        reads.removeAll()
        pendingRefresh.removeAll()
        statuses = fixed
    }

    func waiting(_ kind: PermissionKind) -> Bool { !frozen && statuses[kind] == nil }

    /// spec[impl ui.settings.current]
    /// An answer already on its way can predate a change in System Settings.
    /// Queue one fresh read per busy service. Timer ticks never queue more work.
    func refreshAfterActivation(_ kinds: [PermissionKind] = PermissionKind.allCases) {
        guard !frozen else { return }
        for kind in kinds where reads[kind] != nil || requesting.contains(kind) {
            pendingRefresh.insert(kind)
        }
        refresh(kinds)
    }

    /// A privacy service can stop replying. Keep one independent read per
    /// permission, even across repeated appearances and Welcome timer ticks.
    func refresh(_ kinds: [PermissionKind] = PermissionKind.allCases) {
        guard !frozen else { return }
        for kind in kinds where reads[kind] == nil && !requesting.contains(kind) {
            reads[kind] = Task {
                let status: PermissionStatus?
                switch kind {
                case .microphone: status = await Self.background(microphone)
                case .loginItem: status = await Self.background(loginItem)
                case .notifications: status = await Self.notificationStatus()
                case .automation: status = await Self.background { Self.automationStatus(ask: false) }
                }
                guard !Task.isCancelled else { return }
                reads[kind] = nil
                if pendingRefresh.remove(kind) != nil {
                    refresh([kind])
                    return
                }
                if kind == .automation { publishAutomation(status) }
                else if let status { set(kind, status) }
            }
        }
    }

    /// Keep synchronous macOS calls off the main thread and Swift's cooperative pool.
    private nonisolated static func background<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { result in
            DispatchQueue.global(qos: .utility).async { result.resume(returning: work()) }
        }
    }

    private func begin(_ kind: PermissionKind) -> Bool {
        guard !frozen, !waiting(kind), requesting.insert(kind).inserted else { return false }
        // A status read started before the user's action can return after it.
        reads[kind]?.cancel()
        reads[kind] = nil
        pendingRefresh.remove(kind)
        return true
    }

    private func finishRequest(_ kind: PermissionKind) {
        requesting.remove(kind)
        if pendingRefresh.remove(kind) != nil { refresh([kind]) }
    }

    /// spec[impl ui.button.effect]
    func request(_ kind: PermissionKind, onGranted: (() -> Void)? = nil) {
        guard !frozen, !requesting.contains(kind) else { return }
        let current = status(kind)
        if current.opensSettings {
            if kind == .loginItem { SMAppService.openSystemSettingsLoginItems() }
            else { NSWorkspace.shared.open(kind.settingsURL) }
            return
        }
        if kind == .loginItem {
            setLaunchAtLogin(true) { error in
                if error != nil { SMAppService.openSystemSettingsLoginItems() }
                else if self.status(.loginItem).isGranted { onGranted?() }
            }
            return
        }
        guard begin(kind) else { return }
        Task {
            defer { finishRequest(kind) }
            switch kind {
            case .microphone:
                if await AVCaptureDevice.requestAccess(for: .audio) {
                    set(.microphone, .granted)
                } else {
                    set(.microphone, await Self.background(microphone))
                }
            case .notifications:
                _ = await NotificationManager.shared.requestAuthorization()
                set(.notifications, await Self.notificationStatus())
            case .automation:
                await Self.launchRexInBackground()
                publishAutomation(await Self.background { Self.automationStatus(ask: true) })
            case .loginItem: return
            }
            if !frozen && status(kind).isGranted { onGranted?() }
        }
    }

    /// spec[impl ui.settings.confirm]
    /// The login service can acknowledge registration before its status changes.
    /// Ask once, then confirm with bounded reads. Never retry a write.
    func setLaunchAtLogin(_ enabled: Bool, completion: @escaping (String?) -> Void) {
        guard canChangeLogin, enabled != status(.loginItem).isGranted, begin(.loginItem) else { return }
        loginTarget = enabled
        loginIssue = nil
        Task {
            defer {
                loginTarget = nil
                finishRequest(.loginItem)
            }
            let error: String? = await Self.background { [changeLogin] in
                do { try changeLogin(enabled); return nil }
                catch { return error.localizedDescription }
            }
            guard !frozen else { return }
            var actual = await Self.background(loginItem)
            let expected: PermissionStatus = enabled ? .granted : .notDetermined
            for delay in loginDelays {
                guard !frozen, actual != expected, actual != .needsApproval else { break }
                try? await Task.sleep(for: delay)
                guard !frozen else { return }
                actual = await Self.background(loginItem)
            }
            guard !frozen else { return }
            set(.loginItem, actual)
            if actual != expected && actual != .needsApproval {
                let change = enabled ? "turn on" : "turn off"
                loginIssue = "Vapor couldn’t \(change) Open at login. " +
                    (error ?? "Check Login Items in System Settings.")
            }
            completion(loginIssue)
        }
    }

    private func publishAutomation(_ result: PermissionStatus?) {
        guard !frozen else { return }
        if let result {
            if result == .granted || result == .denied {
                UserDefaults.standard.set(result == .granted, forKey: Self.automationKey)
            }
            set(.automation, result)
        } else if Self.rexAppURL() == nil {
            set(.automation, .unavailable("Install Rex.app in Applications first."))
        } else if UserDefaults.standard.object(forKey: Self.automationKey) != nil {
            set(.automation, UserDefaults.standard.bool(forKey: Self.automationKey) ? .granted : .denied)
        } else {
            set(.automation, .notDetermined)
        }
    }

    private func set(_ kind: PermissionKind, _ status: PermissionStatus) {
        guard !frozen, statuses[kind] != status else { return }
        if kind == .loginItem { loginIssue = nil }
        statuses[kind] = status
    }

    // MARK: - Reading each permission

    /// The shipping capture route runs in Vapor. Checking the embedded speech
    /// service would report another process's status and launch an idle helper.
    nonisolated static func microphoneStatus() -> PermissionStatus {
        microphonePermission(AVCaptureDevice.authorizationStatus(for: .audio))
    }

    nonisolated static func microphonePermission(_ status: AVAuthorizationStatus) -> PermissionStatus {
        switch status {
        case .authorized: return .granted
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        case .restricted: return .unavailable("macOS restricts microphone access on this Mac.")
        @unknown default: return .unavailable("Vapor couldn’t verify microphone access.")
        }
    }

    private nonisolated static func changeLoginItem(_ enabled: Bool) throws {
        if enabled { try SMAppService.mainApp.register() }
        else { try SMAppService.mainApp.unregister() }
    }

    nonisolated static func loginItemStatus() -> PermissionStatus {
        guard NotificationManager.isBundledApp,
              !LocalDaemonDiscovery.isTranslocatedOrDMG(bundlePath: Bundle.main.bundlePath)
        else { return .unavailable("Move Vapor to Applications first.") }
        return loginStatus(SMAppService.mainApp.status)
    }

    nonisolated static func loginStatus(_ status: SMAppService.Status) -> PermissionStatus {
        switch status {
        case .enabled: return .granted
        case .requiresApproval: return .needsApproval
        case .notRegistered: return .notDetermined
        case .notFound: return .unavailable("macOS couldn’t find Vapor. Reopen it from Applications.")
        @unknown default: return .unavailable("Check Login Items in System Settings.")
        }
    }

    static func notificationStatus() async -> PermissionStatus {
        guard NotificationManager.isBundledApp else { return .unavailable("Move Vapor to Applications first.") }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .ephemeral: return .granted
        case .notDetermined, .provisional: return .notDetermined
        default: return .denied
        }
    }

    nonisolated static func rexAppURL() -> URL? {
        let url = URL(fileURLWithPath: RexDistribution.applicationPath)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Whether Vapor may send Apple Events to Rex, or nil while Rex isn't running and
    /// macOS can't say. Asks with a concrete event: a wildcard doesn't reliably prompt.
    nonisolated static func automationStatus(ask: Bool) -> PermissionStatus? {
        let target = NSAppleEventDescriptor(bundleIdentifier: RexDistribution.bundleIdentifier)
        let result: OSStatus = withExtendedLifetime(target) {
            guard let desc = target.aeDesc else { return OSStatus(procNotFound) }
            return AEDeterminePermissionToAutomateTarget(desc, AEEventClass(kCoreEventClass),
                                                         AEEventID(kAEOpenApplication), ask)
        }
        switch result {
        case noErr: return .granted
        case OSStatus(errAEEventNotPermitted): return .denied
        case OSStatus(procNotFound): return nil
        default: return .notDetermined
        }
    }

    /// Opens Rex without taking focus and waits until it takes Apple Events, so macOS can
    /// ask about controlling it.
    private static func launchRexInBackground() async {
        guard let url = rexAppURL() else { return }
        if NSRunningApplication.runningApplications(withBundleIdentifier: RexDistribution.bundleIdentifier).isEmpty {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: config)
        }
        for _ in 0..<25 {
            let ready = await Task.detached { automationStatus(ask: false) != nil }.value
            if ready { return }
            try? await Task.sleep(for: .milliseconds(200))
        }
    }
}
