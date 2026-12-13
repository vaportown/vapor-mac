// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// The reviewed display profile and the saved mark identify different records.
public struct ScopedFuelSource: Equatable, Sendable {
    public let host: String
    public let grant: String

    public init(host: String, grant: String) throws {
        guard !host.isEmpty, host.utf8.count <= 256,
              !host.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              Self.admits(grant, prefix: "f-") else { throw ScopedSessionsReaderError.unavailable }
        self.host = host
        self.grant = grant
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.host.utf8.elementsEqual(rhs.host.utf8) && lhs.grant == rhs.grant
    }

    static func admits(_ value: String, prefix: String) -> Bool {
        value.utf8.count == 34 && value.hasPrefix(prefix) && value.utf8.dropFirst(2).allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }
}

public struct ScopedFuelReader: Sendable {
    /// A replacement grant or transport may have the same public host and source IDs.
    public let mountID = UUID()
    public let source: ScopedFuelSource
    public let usesManagedLocalHost: Bool
    public let read: @Sendable () async throws -> Data

    public init(source: ScopedFuelSource, usesManagedLocalHost: Bool = false, read: @escaping @Sendable () async throws -> Data) {
        self.source = source
        self.usesManagedLocalHost = usesManagedLocalHost
        self.read = read
    }
}

/// This is the validated canonical FuelSeries returned by the host SDK. Integer precision
/// matters because a bounded 256-pass sum is larger than UInt64.
public struct ScopedFuelSeries: Equatable, Sendable {
    public struct Mark: Identifiable, Equatable, Sendable {
        public let id: String
        public let revision: String
        public let start: UInt64
        public let end: UInt64
        public let measuredMicrofuel: String
        public let measured: Int
        public let unpriced: Int
        public let fractionOfPeak: Double
        public var interval: String { ScopedFuelSeries.interval(start, end) }
        public var quantity: String { ScopedFuelSeries.quantity(measuredMicrofuel, measured, unpriced) }
    }

    public let interval: String
    public let quantity: String
    public let marks: [Mark]

    private struct Wire: Decodable {
        struct Window: Decodable {
            let start_secs: UInt64
            let bucket_secs: UInt32
            let buckets: UInt8
        }
        struct Point: Decodable {
            let id: String
            let revision: String
            let start_secs: UInt64
            let measured_microfuel: String
            let measured_passes: UInt16
            let unpriced_passes: UInt16
        }
        let window: Window
        let marks: [Point]
    }

    public init(canonical data: Data) throws {
        guard data.count <= 16 * 1024,
              let wire = try? JSONDecoder().decode(Wire.self, from: data) else { throw ScopedSessionsReaderError.unavailable }
        let count = Int(wire.window.buckets), width = UInt64(wire.window.bucket_secs), start = wire.window.start_secs
        let span = width * UInt64(count)
        guard (1...64).contains(count), width > 0, wire.marks.count == count, start <= 9_007_199_254_740_991 - span
        else { throw ScopedSessionsReaderError.unavailable }

        var ids = Set<String>(), amounts: [Decimal] = []
        var total: Decimal = 0, peak: Decimal = 0
        var measured = 0, unpriced = 0
        for (index, point) in wire.marks.enumerated() {
            let digits = point.measured_microfuel
            measured += Int(point.measured_passes)
            unpriced += Int(point.unpriced_passes)
            guard ids.insert(point.id).inserted, ScopedFuelSource.admits(point.id, prefix: "m-"),
                  ScopedFuelSource.admits(point.revision, prefix: "v-"), point.start_secs == start + UInt64(index) * width,
                  measured + unpriced <= 256, (1...22).contains(digits.utf8.count),
                  digits == "0" || digits.first != "0", digits.utf8.allSatisfy({ (48...57).contains($0) }),
                  let amount = Decimal(string: digits, locale: Locale(identifier: "en_US_POSIX")),
                  amount <= Decimal(Int64.max) * Decimal(Int(point.measured_passes))
            else { throw ScopedSessionsReaderError.unavailable }
            amounts.append(amount)
            total += amount
            peak = max(peak, amount)
        }
        interval = Self.interval(start, start + span)
        quantity = Self.quantity(NSDecimalNumber(decimal: total).stringValue, measured, unpriced)
        marks = zip(wire.marks, amounts).map { point, amount in
            Mark(id: point.id, revision: point.revision, start: point.start_secs, end: point.start_secs + width,
                 measuredMicrofuel: point.measured_microfuel, measured: Int(point.measured_passes),
                 unpriced: Int(point.unpriced_passes),
                 fractionOfPeak: peak > 0 ? NSDecimalNumber(decimal: amount / peak).doubleValue : 0)
        }
    }

    private static func instant(_ seconds: UInt64) -> String {
        // Date.FormatStyle cannot reliably represent dates outside the calendar's supported years.
        guard seconds < 253_402_300_800 else { return "Unix " + String(seconds) }
        return Date(timeIntervalSince1970: Double(seconds)).ISO8601Format()
    }

    static func interval(_ start: UInt64, _ end: UInt64) -> String {
        "[" + instant(start) + ", " + instant(end) + ")"
    }

    static func quantity(_ digits: String, _ measured: Int, _ unpriced: Int) -> String {
        var amount = "0 Fuel"
        if measured > 0 {
            let padded = String(repeating: "0", count: max(0, 7 - digits.count)) + digits
            let integer = padded.dropLast(6)
            var fraction = padded.suffix(6)
            while fraction.last == "0" { fraction = fraction.dropLast() }
            amount = String(integer) + (fraction.isEmpty ? "" : "." + fraction) + " Fuel measured"
        } else if unpriced > 0 {
            amount = "Fuel unknown"
        }
        return amount + " · " + String(measured) + (measured == 1 ? " measured pass" : " measured passes") +
            " · " + String(unpriced) + " unpriced"
    }
}
