// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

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

    public static func acceptsLocation(accuracy: Double, measured: Date, now: Date) -> Bool {
        (0...100).contains(accuracy) && abs(now.timeIntervalSince(measured)) <= 30
    }

    public static func acceptsReminder(delivered: Date, now: Date, issued: Date, expires: Date) -> Bool {
        delivered >= issued && now < expires && (0..<300).contains(now.timeIntervalSince(delivered))
    }
}

/// A user pull waits for an accepted session list from this request (or
/// a newer one). Typing events, Mission reads and cached lists cannot
/// make an offline phone report a successful refresh.
@MainActor
public final class PhoneSessionRefresh {
    public enum Outcome: Equatable, Sendable {
        case updated, interrupted, timedOut
    }

    private let generation: UInt64
    private let channel = AsyncStream.makeStream(of: Outcome.self, bufferingPolicy: .bufferingOldest(1))

    public init(generation: UInt64) {
        self.generation = generation
    }

    public func observe(generation: UInt64, loadedSessionList: Bool) {
        guard loadedSessionList, generation >= self.generation else { return }
        finish(.updated)
    }

    public func interrupt() {
        finish(.interrupted)
    }

    private func finish(_ result: Outcome) {
        channel.continuation.yield(result)
        channel.continuation.finish()
    }

    public func wait(timeout: Duration = .seconds(12)) async -> Outcome {
        let timer = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            finish(.timedOut)
        }
        defer {
            timer.cancel()
            channel.continuation.finish()
        }
        for await result in channel.stream {
            return Task.isCancelled ? .interrupted : result
        }
        return .interrupted
    }
}
