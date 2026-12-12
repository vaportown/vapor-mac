// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// Builds the exact text shown before insertion. No raw sensor reading, calendar
/// metadata, or contact record belongs in the draft or the attachment.
public enum PhoneContext {
    public static func location(latitude: Double, longitude: Double, accuracy: Double,
                                timestamp: Date, now: Date, precise: Bool) -> String? {
        guard (-90...90).contains(latitude), (-180...180).contains(longitude),
              accuracy.isFinite, accuracy >= 0, (0...120).contains(now.timeIntervalSince(timestamp)) else { return nil }
        let format = precise ? "%.5f, %.5f" : "%.1f, %.1f"
        let coordinates = String(format: format, locale: Locale(identifier: "en_US_POSIX"), latitude, longitude)
        let label = precise ? "Location" : "Approximate location"
        return "\(label) at \(timestamp.ISO8601Format()) (latitude, longitude) \(coordinates)"
    }

    public static func contactName(_ name: String) -> String? {
        let parts = name.unicodeScalars.split {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.whitespacesAndNewlines.contains($0)
        }
        let value = parts.map(String.init).joined(separator: " ")
        guard !value.isEmpty, value.utf8.count <= 512 else { return nil }
        return "Selected contact name " + value
    }

    /// Adjacent and overlapping appointments keep a person busy until the
    /// first gap. The caller discards event details before passing intervals.
    public static func busyUntil(_ blocks: [DateInterval], at instant: Date) -> Date? {
        var end = instant
        for block in blocks.sorted(by: { $0.start < $1.start }) {
            if block.start > end { break }
            end = max(end, block.end)
        }
        return end > instant ? end : nil
    }
}
