// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import UIKit
import UserNotifications
import VaporMacCore

/// Handles APNs device token registration and push notification deep-links on iOS.
@MainActor
final class PushNotificationDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    weak var store: IOSPoolStore? {
        didSet {
            if let pendingToken { store?.handleAPNsDeviceToken(pendingToken) }
            if let pendingError { store?.handlePushRegistrationError(pendingError) }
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

    private var pendingToken: String?
    private var pendingError: String?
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

    func requestAuthorizationAndRegister() {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .badge, .sound]) { [weak self] granted, error in
            Task { @MainActor [weak self] in
                if let error {
                    self?.pendingError = error.localizedDescription
                    self?.store?.handlePushRegistrationError(error.localizedDescription)
                    return
                }
                if granted {
                    UIApplication.shared.registerForRemoteNotifications()
                } else {
                    self?.pendingError = "Push notifications are disabled in iOS Settings."
                    self?.store?.handlePushRegistrationError("Push notifications are disabled in iOS Settings.")
                }
            }
        }
    }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        let hexToken = deviceToken.map { String(format: "%02x", $0) }.joined()
        pendingToken = hexToken
        store?.handleAPNsDeviceToken(hexToken)
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        pendingError = error.localizedDescription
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
