// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest

// The simulator can report the new device orientation while accessibility
// is still switching its active window. A live frame read at that moment
// has taken over 100 seconds and failed inside XCTest. Yield before the
// first query, use throwing snapshots, and leave the application controls
// alone until the new layout has held across two complete observations.
@MainActor
func settledRotation(landscape: Bool, seconds: TimeInterval, change: () -> Void,
                     now: () -> TimeInterval,
                     pause: (TimeInterval) async throws -> Void,
                     frame: () -> CGRect?, content: () -> Bool) async throws -> Bool {
    try Task.checkCancellation()
    // The simulator can block inside the orientation request for 32 seconds.
    // Keep the existing settlement budget after the request returns, bounded
    // by the shared tab's one-minute limit for the whole transition.
    let limit = now() + 60
    change()
    let end = min(limit, now() + seconds)
    var poll = SheetTransitionPoll(deadline: end)
    var previous: CGRect?
    while let delay = poll.nextDelay(at: now()) {
        try await pause(delay)
        try Task.checkCancellation()
        guard now() < end else { return false }
        guard let bounds = frame(), !bounds.isEmpty, !bounds.isInfinite,
              bounds.origin.x.isFinite, bounds.origin.y.isFinite,
              bounds.width.isFinite, bounds.height.isFinite,
              landscape ? bounds.width > bounds.height : bounds.width < bounds.height else {
            previous = nil
            continue
        }
        guard now() < end else { return false }
        if previous == bounds, content() { return now() < end }
        previous = bounds
    }
    return false
}

@MainActor
func rotateWindow(_ window: XCUIElement, landscape: Bool, seconds: TimeInterval,
                  content: () -> Bool = { true }) async throws -> Bool {
    try await settledRotation(landscape: landscape, seconds: seconds, change: {
        XCTContext.runActivity(named: landscape ? "Request landscape once" : "Request portrait once") { _ in
            XCUIDevice.shared.orientation = landscape ? .landscapeLeft : .portrait
        }
    }, now: { ProcessInfo.processInfo.systemUptime },
       pause: { try await Task.sleep(for: .seconds($0)) },
       frame: { try? window.snapshot().frame }, content: content)
}
