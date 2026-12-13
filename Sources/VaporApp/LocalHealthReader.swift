// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation

/// Reads are on demand. Only the settings action can change capture, and
/// it verifies the result with one read before showing more measurements.
@MainActor @Observable
final class LocalHealthReader {
    typealias Load = @MainActor ([String]) async throws -> Data

    private(set) var report: LocalHealthReport?
    private(set) var failed = false
    private(set) var changing = false
    private(set) var changeUnconfirmed = false
    @ObservationIgnored private var scope: LocalHealthContext.Target?
    @ObservationIgnored private var generation: UInt64 = 0

    func clear() {
        generation &+= 1
        report = nil
        scope = nil
        failed = false
        changing = false
        changeUnconfirmed = false
    }

    func read(_ target: LocalHealthContext.Target, using load: Load) async {
        await request(target, change: nil, using: load)
    }

    // spec[impl health.development.local]
    func changeCapture(_ enabled: Bool, using load: Load) async {
        guard scope == .mac, let report, report.development.enabled != enabled else { return }
        await request(.mac, change: enabled, using: load)
    }

    private func request(_ target: LocalHealthContext.Target, change: Bool?, using load: Load) async {
        clear()
        changing = change != nil
        let request = generation
        defer { if generation == request { changing = false } }
        do {
            try Task.checkCancellation()
            if let change {
                _ = try await load(["health", "development", change ? "on" : "off"])
                guard generation == request, !Task.isCancelled else { return }
            }
            let data = try await load(target.arguments)
            guard generation == request, !Task.isCancelled else { return }
            let value = try LocalHealthReport.read(data)
            let capture = value.development
            if let change, capture.enabled != change {
                throw CocoaError(.fileReadCorruptFile)
            }
            // Stop and erase covers every build. Refresh must also reject
            // a disabled report that lists development measurements.
            // spec[impl health.development.local]
            if target == .mac, !capture.enabled {
                guard capture.current.observations == 0, capture.otherBuildObservations == 0,
                      capture.previous == nil, capture.comparisons.isEmpty else {
                    throw CocoaError(.fileReadCorruptFile)
                }
            }
            report = value
            scope = target
        } catch {
            guard generation == request, !Task.isCancelled else { return }
            failed = true
            changeUnconfirmed = change != nil
        }
    }
}
