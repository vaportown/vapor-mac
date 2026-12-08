import AppKit
import AVFoundation
import Carbon
import Foundation
import ServiceManagement
import UserNotifications
import VaporMacCore

/// Reads and requests the macOS permissions Vapor uses, and keeps their status current
/// while a window shows them: a change made in System Settings appears within a second.
@MainActor
@Observable
final class PermissionCenter {
    static let shared = PermissionCenter()

    private(set) var statuses: [PermissionKind: PermissionStatus] = [:]
    private(set) var requesting: Set<PermissionKind> = []
    private var watchers = 0
    private var timer: Timer?
    private var activationObserver: NSObjectProtocol?

    func status(_ kind: PermissionKind) -> PermissionStatus { statuses[kind] ?? .notDetermined }

    /// Starts live updates; each call is matched by `stopWatching`.
    func startWatching() {
        watchers += 1
        guard watchers == 1 else { return }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        // Coming back from System Settings is when things change.
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    func stopWatching() {
        watchers = max(0, watchers - 1)
        guard watchers == 0 else { return }
        timer?.invalidate()
        timer = nil
        if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) }
        activationObserver = nil
    }

    /// Fixed statuses for offscreen snapshots, which must not read this Mac's settings.
    private var frozen = false
    func freeze(_ fixed: [PermissionKind: PermissionStatus]) {
        frozen = true
        statuses = fixed
    }

    func refresh() {
        guard !frozen else { return }
        set(.microphone, Self.microphoneStatus())
        set(.loginItem, Self.loginItemStatus())
        Task {
            let notifications = await Self.notificationStatus()
            set(.notifications, notifications)
            // Asking Apple Events without a prompt can still block briefly; keep it off main.
            let automation = await Task.detached(priority: .utility) { Self.automationStatus(ask: false) }.value
            // While Rex is closed macOS can't answer; keep what it said last.
            set(.automation, automation ?? (statuses[.automation].flatMap { $0 == .granted || $0 == .denied ? $0 : nil }
                                            ?? .notDetermined))
        }
    }

    /// Asks macOS in context, or opens the pane in System Settings once it can't ask.
    func request(_ kind: PermissionKind, onGranted: (() -> Void)? = nil) {
        let current = status(kind)
        if current.opensSettings {
            if kind == .loginItem { SMAppService.openSystemSettingsLoginItems() }
            else { NSWorkspace.shared.open(kind.settingsURL) }
            return
        }
        guard !requesting.contains(kind) else { return }
        requesting.insert(kind)
        Task {
            defer { requesting.remove(kind); refresh() }
            switch kind {
            case .microphone:
                _ = await AVCaptureDevice.requestAccess(for: .audio)
            case .notifications:
                _ = await NotificationManager.shared.requestAuthorization()
            case .loginItem:
                try? SMAppService.mainApp.register()
            case .automation:
                await Self.launchRexInBackground()
                _ = await Task.detached(priority: .userInitiated) { Self.automationStatus(ask: true) }.value
            }
            if status(kind) == .granted || Self.immediateStatus(kind) == .granted { onGranted?() }
        }
    }

    private func set(_ kind: PermissionKind, _ status: PermissionStatus) {
        if statuses[kind] != status { statuses[kind] = status }
    }

    private static func immediateStatus(_ kind: PermissionKind) -> PermissionStatus? {
        switch kind {
        case .microphone: return microphoneStatus()
        case .loginItem: return loginItemStatus()
        default: return nil
        }
    }

    // MARK: - Reading each permission

    nonisolated static func microphoneStatus() -> PermissionStatus {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .granted
        case .notDetermined: return .notDetermined
        default: return .denied
        }
    }

    static func loginItemStatus() -> PermissionStatus {
        guard NotificationManager.isBundledApp else { return .unavailable("Works once Vapor runs from Applications.") }
        switch SMAppService.mainApp.status {
        case .enabled: return .granted
        case .requiresApproval: return .needsApproval
        default: return .notDetermined
        }
    }

    static func notificationStatus() async -> PermissionStatus {
        guard NotificationManager.isBundledApp else { return .unavailable("Works once Vapor runs from Applications.") }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral: return .granted
        case .notDetermined: return .notDetermined
        default: return .denied
        }
    }

    /// Whether Vapor may send Apple Events to Rex. macOS answers only while Rex runs.
    /// Nil while Rex isn't running, when macOS can't say.
    nonisolated static func automationStatus(ask: Bool) -> PermissionStatus? {
        guard RexInstaller.installedURL()?.pathExtension == "app" else {
            return .unavailable("Install Rex first.")
        }
        let target = NSAppleEventDescriptor(bundleIdentifier: RexDistribution.bundleIdentifier)
        guard let desc = target.aeDesc else { return .notDetermined }
        let result = AEDeterminePermissionToAutomateTarget(desc, typeWildCard, typeWildCard, ask)
        switch result {
        case noErr: return .granted
        case OSStatus(errAEEventNotPermitted): return .denied
        case OSStatus(errAEEventWouldRequireUserConsent): return .notDetermined
        case OSStatus(procNotFound): return nil
        default: return .notDetermined
        }
    }

    /// Opens Rex without taking focus, so macOS can ask about controlling it.
    private static func launchRexInBackground() async {
        guard let url = RexInstaller.installedURL(), url.pathExtension == "app" else { return }
        if NSRunningApplication.runningApplications(withBundleIdentifier: RexDistribution.bundleIdentifier).isEmpty {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: config)
            // Give Rex a moment to register for Apple Events.
            try? await Task.sleep(for: .milliseconds(800))
        }
    }
}
