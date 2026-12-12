// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

/// One foreground alert per request, whether the socket or the matching push arrives first.
/// Only the identifiers and delivery times stay in memory. A reconnect requires a new list.
/// spec[impl notification.system.single]
public struct ForegroundSessionHaptics: Sendable {
    public struct WaitingPush: Hashable, Sendable {
        fileprivate let host: String
        fileprivate let id: String

        public init?(_ userInfo: [AnyHashable: Any]) {
            guard let event = userInfo["vapor"] as? [String: Any],
                  event["eventType"] as? String == "task_updated", event["status"] as? String == "waiting",
                  let host = event["hostId"] as? String, !host.isEmpty,
                  let id = event["taskId"] as? String, !id.isEmpty else { return nil }
            self.init(host: host, id: id)
        }

        fileprivate init(host: String, id: String) {
            self.host = host
            self.id = id
        }
    }

    private struct Delivery: Sendable {
        let time: UInt64
        /// A push delivered before the session update has no request clock.
        let since: UInt64?
    }

    private var recent: [WaitingPush: Delivery] = [:]
    private var liveList = false
    private var lastPulse: UInt64?
    public init() {}

    /// The reducer already rejects snapshots, repeats, and stale updates. A burst of
    /// different sessions changes every badge but produces at most one pulse in five seconds.
    public mutating func receive(_ update: SurfaceUpdate, state: PoolState, active: @autoclosure () -> Bool,
                                 quiet: @autoclosure () -> Bool = false, now: UInt64) -> Bool {
        guard case .connected = state.connection, !state.subscriptionRequired else {
            self = Self()
            return false
        }
        if update.needsBaseline { liveList = false }
        if update.loadedSessionList { liveList = true }
        guard liveList, state.hasInitialSnapshot,
              let intent = update.intents.first(where: { $0.category == NotificationPolicy.needsYouCategory }),
              active(), !quiet(),
              let row = state.filteredTasks.first(where: { $0.needsYou && NeedsYouReminders.identifier(for: $0) == intent.identifier }),
              let host = row.hostId, let since = row.attention?.sinceSecs else { return false }
        let key = WaitingPush(host: host, id: row.id)
        prune(now)
        guard recent[key] == nil else { return false }
        remember(key, at: now, since: since)
        if let lastPulse, now >= lastPulse, now - lastPulse < 5 { return false }
        lastPulse = now
        return true
    }

    public mutating func suppressBanner(_ push: WaitingPush, state: PoolState, now: UInt64) -> Bool {
        prune(now)
        if let since = recent[push]?.since, liveList, state.hasInitialSnapshot, !state.subscriptionRequired,
           state.filteredTasks.contains(where: {
               $0.hostId == push.host && $0.id == push.id && $0.needsYou && $0.attention?.sinceSecs == since
           }) { return true }
        remember(push, at: now, since: nil)
        return false
    }

    private mutating func prune(_ now: UInt64) {
        recent = recent.filter { now >= $0.value.time && now - $0.value.time < NotificationPolicy.needsYouCooldownSecs }
    }

    private mutating func remember(_ key: WaitingPush, at time: UInt64, since: UInt64?) {
        if recent.count >= 128, recent[key] == nil, let oldest = recent.min(by: { $0.value.time < $1.value.time }) {
            recent.removeValue(forKey: oldest.key)
        }
        recent[key] = Delivery(time: time, since: since)
    }
}
