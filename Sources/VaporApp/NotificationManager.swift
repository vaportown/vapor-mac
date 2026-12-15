// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Foundation
import UserNotifications
import VaporMacCore

/// How macOS shows Vapor's notifications. Only the person can change it, in System Settings.
enum NotificationDelivery: Equatable {
    /// Alerts stay on screen until dismissed.
    case alerts
    /// Banners leave after a few seconds.
    case banners
    /// Notifications for Vapor are turned off in System Settings.
    case blocked
}

@MainActor
protocol SessionNotificationDelivering: AnyObject {
    func post(_ intent: NotificationIntent)
    func withdraw(_ identifiers: [String])
    func readIdentifiers(_ receive: @escaping @MainActor (Set<String>) -> Void)
}

/// Bundle-guarded wrapper around `UNUserNotificationCenter`.
@MainActor
final class NotificationManager: NSObject, UNUserNotificationCenterDelegate, NotificationAuthorizing, SessionNotificationDelivering {
    static let shared = NotificationManager()

    var isPopoverOpen = false
    var onNotificationClick: (@MainActor () -> Void)?

    /// True only when running inside a proper `.app` bundle with a bundle identifier.
    nonisolated static var isBundledApp: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    private override init() {
        super.init()
    }

    func registerDelegateIfBundled() {
        guard Self.isBundledApp else { return }
        UNUserNotificationCenter.current().delegate = self
    }

    func requestAuthorization() async -> Bool {
        guard Self.isBundledApp else { return false }
        do {
            return try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound])
        } catch {
            return false
        }
    }

    func post(_ intent: NotificationIntent) {
        guard Self.isBundledApp else { return }
        let content = UNMutableNotificationContent()
        content.title = intent.title
        content.body = intent.body
        content.sound = .default
        content.categoryIdentifier = intent.category
        if intent.category == NotificationPolicy.needsYouCategory {
            // A session waiting on the person breaks through Focus where the person allows
            // it, and the same identifier replaces the session's earlier banner.
            content.interruptionLevel = .timeSensitive
            content.threadIdentifier = intent.identifier
        }

        let request = UNNotificationRequest(
            identifier: intent.identifier,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    /// Takes back notifications whose request was answered, so Notification Center lists
    /// only sessions that still need the person.
    func withdraw(_ identifiers: [String]) {
        guard Self.isBundledApp, !identifiers.isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
    }

    func readIdentifiers(_ receive: @escaping @MainActor (Set<String>) -> Void) {
        guard Self.isBundledApp else { receive([]); return }
        Task {
            let center = UNUserNotificationCenter.current()
            let pending = await center.pendingNotificationRequests().map(\.identifier)
            let delivered = await center.deliveredNotifications().map(\.request.identifier)
            receive(Set(pending).union(delivered))
        }
    }

    func authorization() async -> NotificationAuthorization {
        guard Self.isBundledApp else { return .denied }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return Self.authorization(settings.authorizationStatus)
    }

    nonisolated static func authorization(_ status: UNAuthorizationStatus) -> NotificationAuthorization {
        switch status {
        // Quiet provisional delivery never shows an alert, so Vapor still asks for one.
        case .notDetermined, .provisional: return .notDetermined
        case .denied: return .denied
        default: return .allowed
        }
    }

    /// How macOS shows Vapor's notifications, for the hint under Settings, Notifications.
    /// `nil` outside an app bundle or before macOS has asked.
    func delivery() async -> NotificationDelivery? {
        guard Self.isBundledApp else { return nil }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch Self.authorization(settings.authorizationStatus) {
        case .notDetermined: return nil
        case .denied: return .blocked
        case .allowed: return settings.alertStyle == .alert ? .alerts : .banners
        }
    }

    /// Opens Vapor's page in System Settings, Notifications.
    func openNotificationSettings() {
        let id = Bundle.main.bundleIdentifier ?? ""
        let pane = "x-apple.systempreferences:com.apple.Notifications-Settings.extension"
        let url = URL(string: id.isEmpty ? pane : "\(pane)?id=\(id)") ?? URL(string: pane)
        if let url { NSWorkspace.shared.open(url) }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let open = await MainActor.run { self.isPopoverOpen }
        return open ? [] : [.banner, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        await MainActor.run {
            NSApplication.shared.activate(ignoringOtherApps: true)
            self.onNotificationClick?()
        }
    }
}
