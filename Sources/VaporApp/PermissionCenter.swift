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
    @ObservationIgnored private var checkingAutomation = false
    /// Fixed statuses for offscreen snapshots, which must not read this Mac's settings.
    @ObservationIgnored private var frozen = false
    /// macOS answers about Automation only while Rex runs; this keeps its last answer.
    private static let automationKey = "vapor.permissions.automation"

    func status(_ kind: PermissionKind) -> PermissionStatus { statuses[kind] ?? .notDetermined }

    func startWatching() {
        guard !isWatching else { return }
        isWatching = true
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
        statuses = fixed
    }

    func refresh() {
        guard !frozen else { return }
        set(.microphone, Self.microphoneStatus())
        set(.loginItem, Self.loginItemStatus())
        Task {
            set(.notifications, await Self.notificationStatus())
            await refreshAutomation(ask: false)
        }
    }

    /// Asks macOS in context, or opens the pane in System Settings once it can't ask.
    /// `onGranted` runs when the permission ends up allowed.
    func request(_ kind: PermissionKind, onGranted: (() -> Void)? = nil) {
        let current = status(kind)
        if current.opensSettings {
            if kind == .loginItem { SMAppService.openSystemSettingsLoginItems() }
            else { NSWorkspace.shared.open(kind.settingsURL) }
            return
        }
        guard !requesting.contains(kind), !frozen else { return }
        requesting.insert(kind)
        Task {
            switch kind {
            case .microphone:
                _ = await AVCaptureDevice.requestAccess(for: .audio)
                set(.microphone, Self.microphoneStatus())
            case .notifications:
                _ = await NotificationManager.shared.requestAuthorization()
                set(.notifications, await Self.notificationStatus())
            case .loginItem:
                do { try SMAppService.mainApp.register() } catch {
                    // macOS can refuse outright; Login Items is where the person fixes it.
                    SMAppService.openSystemSettingsLoginItems()
                }
                set(.loginItem, Self.loginItemStatus())
            case .automation:
                await Self.launchRexInBackground()
                await refreshAutomation(ask: true)
            }
            requesting.remove(kind)
            if status(kind).isGranted { onGranted?() }
        }
    }

    private func refreshAutomation(ask: Bool) async {
        guard ask || !checkingAutomation else { return }
        checkingAutomation = true
        defer { checkingAutomation = false }
        let result = await Task.detached(priority: ask ? .userInitiated : .utility) {
            Self.automationStatus(ask: ask)
        }.value
        if let result {
            if result == .granted || result == .denied {
                UserDefaults.standard.set(result == .granted, forKey: Self.automationKey)
            }
            set(.automation, result)
        } else if UserDefaults.standard.object(forKey: Self.automationKey) != nil {
            set(.automation, UserDefaults.standard.bool(forKey: Self.automationKey) ? .granted : .denied)
        } else {
            set(.automation, Self.rexAppURL() == nil ? .unavailable("Needs the Rex app.") : .notDetermined)
        }
    }

    private func set(_ kind: PermissionKind, _ status: PermissionStatus) {
        if statuses[kind] != status { statuses[kind] = status }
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
        guard NotificationManager.isBundledApp,
              !LocalDaemonDiscovery.isTranslocatedOrDMG(bundlePath: Bundle.main.bundlePath)
        else { return .unavailable("Move Vapor to Applications first.") }
        switch SMAppService.mainApp.status {
        case .enabled: return .granted
        case .requiresApproval: return .needsApproval
        default: return .notDetermined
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
