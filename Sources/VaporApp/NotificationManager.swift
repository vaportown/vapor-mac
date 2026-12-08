import AppKit
import Foundation
import UserNotifications
import VaporMacCore

/// Bundle-guarded wrapper around `UNUserNotificationCenter`.
@MainActor
final class NotificationManager: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationManager()

    var isPopoverOpen = false
    var onNotificationClick: (@MainActor () -> Void)?

    /// True only when running inside a proper `.app` bundle with a bundle identifier.
    static var isBundledApp: Bool {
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

    /// Withdraws every delivered needs-you notification except `keep`: on launch, the ones
    /// an earlier run left for sessions that no longer need the person.
    func withdrawNeedsYou(except keep: Set<String>) {
        guard Self.isBundledApp else { return }
        Task {
            let center = UNUserNotificationCenter.current()
            let stale = await center.deliveredNotifications().map(\.request.identifier).filter {
                $0.hasPrefix("needs_you:") && !keep.contains($0)
            }
            if !stale.isEmpty { center.removeDeliveredNotifications(withIdentifiers: stale) }
        }
    }

    /// `true` when macOS shows Vapor's notifications as alerts, which stay on screen until
    /// dismissed. Banners leave after a few seconds; only the person can change the style.
    func showsPersistentAlerts() async -> Bool? {
        guard Self.isBundledApp else { return nil }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        guard settings.authorizationStatus == .authorized else { return nil }
        return settings.alertStyle == .alert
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
