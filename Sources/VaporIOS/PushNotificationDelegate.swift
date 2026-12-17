// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import UIKit
import UserNotifications
import VaporMacCore

enum IOSNotificationAccess {
    static func read() async -> PhoneNotifications.Access {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized: return .authorized(alerts: settings.alertSetting == .enabled)
        case .provisional: return .provisional
        case .ephemeral: return .ephemeral
        case .denied: return .denied
        case .notDetermined: return .notDetermined
        @unknown default: return .unknown
        }
    }

    static func request() async {
        // The following settings read is authoritative even if the prompt failed.
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])
    }
}

/// Handles APNs device token registration and push notification deep-links on iOS.
@MainActor
final class PushNotificationDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    weak var store: IOSPoolStore? {
        didSet {
            if let store, let pendingRoute {
                self.pendingRoute = nil
                store.handlePushRoute(pendingRoute)
            }
        }
    }
    func leaveWorkspace() {
        store = nil
        pendingRoute = nil
    }

    private var pendingRoute: PushRoute?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        IOSSpeechFinalization.register()
        UNUserNotificationCenter.current().delegate = self
        let confirm = UNNotificationAction(identifier: IOSPlaceMonitor.confirm, title: "Send saved command",
                                           options: [.authenticationRequired, .foreground])
        UNUserNotificationCenter.current().setNotificationCategories([
            UNNotificationCategory(identifier: IOSPlaceMonitor.category, actions: [confirm], intentIdentifiers: [])
        ])
        return true
    }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        let hexToken = deviceToken.map { String(format: "%02x", $0) }.joined()
        store?.handleAPNsDeviceToken(hexToken)
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        store?.handlePushRegistrationError(error.localizedDescription)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let waiting = ForegroundSessionHaptics.WaitingPush(notification.request.content.userInfo)
        let level = notification.request.content.interruptionLevel
        let urgent = level == .critical || level == .timeSensitive
        return await MainActor.run { [weak self] in
            #if DEBUG && targetEnvironment(simulator)
            // Put the fixture in Notification Center before the runner presses Home.
            if IOSPreviewScenario.current == .sessionAlert { return [.list] }
            #endif
            if IOSReviewedSessions.isSelected { return [] }
            if PhoneAvailability.shared.quiet(urgent: urgent) { return [.list, .badge] }
            if let waiting, self?.store?.alreadyShown(waiting) == true { return [.badge] }
            return [.banner, .sound, .badge]
        }
    }

    // spec[impl notification.reach.interfaces-and-triggers]
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completion: @escaping @Sendable () -> Void
    ) {
        // UIKit updates the scene snapshot in this callback. Swift’s async delegate
        // bridge can call it off the main thread even after a main-actor hop.
        let action = responseAction(for: response)
        Task { @MainActor in
            defer { completion() }
            await action?()
        }
    }

    private nonisolated func responseAction(
        for response: UNNotificationResponse
    ) -> (@MainActor @Sendable () async -> Void)? {
        let request = response.notification.request
        if request.content.categoryIdentifier == IOSPlaceMonitor.category {
            guard request.trigger is UNLocationNotificationTrigger, response.actionIdentifier == IOSPlaceMonitor.confirm,
                  let id = UUID(uuidString: request.identifier) else { return nil }
            let delivered = response.notification.date
            return { await IOSPlaceMonitor.shared.respond(id, delivered: delivered) }
        }
        let info = request.content.userInfo
        guard JSONSerialization.isValidJSONObject(info),
              let data = try? JSONSerialization.data(withJSONObject: info),
              let route = try? JSONDecoder().decode(PushRoute.self, from: data) else { return nil }
        return { [weak self] in
            guard let self, !IOSReviewedSessions.isSelected else { return }
            if let store = self.store {
                store.handlePushRoute(route)
            } else {
                self.pendingRoute = route
            }
        }
    }
}
