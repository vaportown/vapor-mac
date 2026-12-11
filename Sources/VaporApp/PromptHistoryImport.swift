// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation
import VaporMacCore

/// Settings keeps the reviewed host and time window while its local command runs.
@MainActor @Observable final class PromptHistoryImport {
    struct Window: Equatable {
        let host: String
        let after: UInt64
        let before: UInt64

        init?(host: String, from: Date, through: Date, now: Date, calendar: Calendar = .current) {
            guard !host.isEmpty, calendar.startOfDay(for: from) <= calendar.startOfDay(for: through) else { return nil }
            var dates = ComposerHistoryFilter()
            dates.setDays(from: from, through: through, calendar: calendar)
            guard let after = dates.after, let end = dates.before, now.timeIntervalSince1970 >= 0 else { return nil }
            let before = min(end, UInt64(now.timeIntervalSince1970) + 1)
            guard after < before else { return nil }
            self.host = host
            self.after = after
            self.before = before
        }

        func arguments(apply: Bool) -> [String] {
            ["history", "import", "--after", String(after), "--before", String(before), "--refresh-changed-sources"]
                + (apply ? ["--apply"] : [])
        }
    }

    struct Counts: Equatable {
        let changes: Int
        let unavailable: Int

        init(_ output: Data, window: Window, apply: Bool) throws {
            struct Reply: Decodable {
                let mode: String
                let after, before: UInt64
                let admissible, changed, unavailable: Int?
            }
            let reply = try JSONDecoder().decode(Reply.self, from: output)
            guard reply.mode == (apply ? "applied" : "dry_run"), reply.after == window.after,
                  reply.before == window.before else { throw CocoaError(.fileReadCorruptFile) }
            changes = (apply ? reply.changed : reply.admissible) ?? 0
            unavailable = reply.unavailable ?? 0
            guard changes >= 0, unavailable >= 0 else { throw CocoaError(.fileReadCorruptFile) }
        }
    }

    enum Phase: Equatable {
        case idle, previewing(Window), reviewing(Window, Counts), importing(Window), finished(Window, Counts), failed(Window, applying: Bool)

        var window: Window? {
            switch self {
            case .idle: nil
            case .previewing(let window), .reviewing(let window, _), .importing(let window),
                 .finished(let window, _), .failed(let window, _): window
            }
        }
    }

    var firstDay = Calendar.current.startOfDay(for: Calendar.current.date(byAdding: .day, value: -6, to: Date()) ?? Date()) {
        didSet {
            if lastDay < firstDay { lastDay = firstDay }
            reset()
        }
    }
    var lastDay = Calendar.current.startOfDay(for: Date()) { didSet { reset() } }
    private(set) var phase: Phase = .idle
    var busy: Bool {
        switch phase {
        case .previewing, .importing: true
        default: false
        }
    }

    func phase(for host: String) -> Phase {
        phase.window?.host == host ? phase : .idle
    }
    typealias Run = @MainActor (Window, Bool) async throws -> Data

    func reset() {
        if !busy { phase = .idle }
    }

    func preview(_ window: Window, run: Run) async {
        guard !busy else { return }
        phase = .previewing(window)
        do {
            phase = .reviewing(window, try Counts(await run(window, false), window: window, apply: false))
        } catch { phase = .failed(window, applying: false) }
    }

    func apply(on host: String, run: Run) async {
        guard case let .reviewing(window, counts) = phase, counts.changes > 0 else { return }
        guard window.host == host else { reset(); return }
        phase = .importing(window)
        do {
            phase = .finished(window, try Counts(await run(window, true), window: window, apply: true))
        } catch { phase = .failed(window, applying: true) }
    }
}
