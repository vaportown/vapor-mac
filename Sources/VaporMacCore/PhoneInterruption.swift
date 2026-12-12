// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// spec[ref notification.inbox.always]
/// This changes presentation only. It never acknowledges or removes a question.
public enum PhoneInterruption {
    public static func quiet(now: Date, until: Date?, inCar: Bool, urgent: Bool) -> Bool {
        guard !urgent else { return false }
        if let until, until > now, until.timeIntervalSince(now) <= 86400 { return true }
        // Core Motion reports changes. One high-confidence reading can cover a long trip.
        return inCar
    }

    public static func acceptsReminder(delivered: Date, now: Date, issued: Date, expires: Date) -> Bool {
        delivered >= issued && now < expires && (0..<300).contains(now.timeIntervalSince(delivered))
    }
}
