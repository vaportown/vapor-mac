// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporMacCore

/// What macOS reports and asks about Vapor's notifications. `NotificationManager` answers
/// for the app; tests give a fake.
@MainActor
protocol NotificationAuthorizing: AnyObject {
    func authorization() async -> NotificationAuthorization
    /// Shows macOS's prompt when macOS has never asked; returns whether it allows them.
    func requestAuthorization() async -> Bool
}

extension NotificationPreference {
    /// The person's switch, on when they never chose.
    static func load(from defaults: UserDefaults) -> Bool {
        isEnabled(stored: defaults.object(forKey: key) as? Bool)
    }

    static func save(_ enabled: Bool, to defaults: UserDefaults) {
        defaults.set(enabled, forKey: key)
    }
}

@MainActor
enum NotificationLaunch {
    /// Asks macOS once when Vapor's switch is on and macOS has never asked, and returns what
    /// macOS allows afterwards. A denial is never asked again; Settings shows the way to fix it.
    @discardableResult
    static func prepare(enabled: Bool, welcomeShown: Bool,
                        center: some NotificationAuthorizing) async -> NotificationAuthorization {
        let current = await center.authorization()
        guard !Task.isCancelled, NotificationLaunchPolicy.asksAtLaunch(enabled: enabled, authorization: current,
                                                    welcomeShown: welcomeShown) else { return current }
        _ = await center.requestAuthorization()
        return await center.authorization()
    }
}
