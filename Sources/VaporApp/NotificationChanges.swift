// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation
import VaporMacCore

/// One local event reader for the current connection. Each view gets only a
/// signal to repeat its existing read. A scoped form never learns other IDs.
@MainActor @Observable
final class NotificationChanges {
    typealias Current = @MainActor @Sendable () -> Bool
    typealias Read = @MainActor @Sendable (UInt64?) async throws -> NotificationEventPage
    private struct Listener {
        let id: String?
        let output: AsyncStream<Void>.Continuation
    }

    private(set) var visit = UUID()
    private(set) var closed = false
    @ObservationIgnored private var listeners: [UUID: Listener] = [:]
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var ready = false
    @ObservationIgnored private var current: Current?

    func subscribe(_ id: String?, host: String, current: @escaping Current, read: @escaping Read) -> AsyncStream<Void> {
        let (stream, output) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        guard !closed, current(), !Task.isCancelled else {
            if !closed { output.yield(()) }
            output.finish()
            return stream
        }
        let key = UUID()
        listeners[key] = Listener(id: id, output: output)
        output.onTermination = { [weak self] _ in
            Task { @MainActor in self?.remove(key) }
        }
        if ready { output.yield(()) }
        if worker == nil {
            self.current = current
            worker = Task { [weak self] in await self?.follow(host: host, read: read) }
        }
        return stream
    }

    private func remove(_ key: UUID) {
        listeners.removeValue(forKey: key)
        if listeners.isEmpty { stop() }
    }

    private func stop() {
        worker?.cancel()
        worker = nil
        current = nil
        ready = false
    }

    // A lost permission or changed host can disappear and return between renders.
    func checkAccess() {
        if current?() == false { invalidate() }
    }

    func shutdown() {
        closed = true
        invalidate()
    }

    private func invalidate() {
        stop()
        visit = UUID()
        for listener in listeners.values {
            if !closed { listener.output.yield(()) }
            listener.output.finish()
        }
        listeners.removeAll()
    }

    private func signal(_ changed: Set<String>?) {
        guard changed?.isEmpty != true else { return }
        ready = true
        for listener in listeners.values {
            if let id = listener.id, changed?.contains(id) == false { continue }
            listener.output.yield(())
        }
    }

    private func follow(host: String, read: Read) async {
        var cursor: (log: String, after: UInt64)?
        var previousReset = false
        while !Task.isCancelled {
            guard current?() == true else { invalidate(); return }
            do {
                let start = ContinuousClock.now
                let page = try await read(cursor?.after)
                guard !Task.isCancelled else { return }
                guard current?() == true else { invalidate(); return }
                guard SessionIdentity.same(host, page.host) else { throw VaporClientError.invalidResponse }
                let changed = try page.changes(since: cursor)
                // A real log replacement can return immediately, as can a
                // forward gap. Repeated resets or a gap at the current head
                // must not restart all local form helpers in a tight loop.
                if let cursor {
                    let reset = !SessionIdentity.same(cursor.log, page.log) || page.head < cursor.after
                    let stalled = reset ? previousReset : page.empty || page.head == cursor.after
                    if stalled && start.duration(to: .now) < .seconds(1) {
                        throw VaporClientError.invalidResponse
                    }
                    previousReset = reset
                }
                cursor = (page.log, changed == nil ? page.head : page.next)
                signal(changed)
            } catch {
                guard !Task.isCancelled else { return }
                guard current?() == true else { invalidate(); return }
                cursor = nil
                previousReset = false
                signal(nil)
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
    }
}
