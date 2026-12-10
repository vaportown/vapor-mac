// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// Decides when a click outside the menu bar panel should close it.
///
/// The panel closes when a press that began elsewhere comes up, so a file dragged in from
/// another app can be dropped on it. Two presses are never this tracker's to act on: the
/// one that opened the panel (its release arrives after watching starts, with no press
/// seen) and any press on the panel's own menu bar icon, which the icon handles itself.
public struct OutsidePressTracker: Sendable {
    public enum Event: Sendable {
        case leftDown(CGPoint)
        case leftDragged
        case leftUp(CGPoint)
        case rightDown(CGPoint)
    }

    public enum Decision: Sendable, Equatable {
        case keepOpen
        case close
    }

    /// A press seen from its start, outside the icon, while the panel was open.
    private var pressIsTracked = false
    private var pressIsDrag = false

    public init() {}

    /// Plain arithmetic, so this file needs nothing beyond Foundation on any platform.
    private static func rect(_ rect: CGRect, contains point: CGPoint) -> Bool {
        point.x >= rect.origin.x && point.x < rect.origin.x + rect.size.width
            && point.y >= rect.origin.y && point.y < rect.origin.y + rect.size.height
    }

    /// `panel` and `anchor` (the menu bar icon, when its frame is known) are in the same
    /// screen coordinates as the event's point.
    public mutating func handle(_ event: Event, panel: CGRect, anchor: CGRect?) -> Decision {
        switch event {
        case .leftDown(let point):
            pressIsTracked = !(anchor.map { Self.rect($0, contains: point) } ?? false)
            pressIsDrag = false
            return .keepOpen
        case .leftDragged:
            if pressIsTracked {
                pressIsDrag = true
            }
            return .keepOpen
        case .leftUp(let point):
            let tracked = pressIsTracked
            let drag = pressIsDrag
            pressIsTracked = false
            pressIsDrag = false
            guard tracked else { return .keepOpen }
            if drag && Self.rect(panel, contains: point) {
                return .keepOpen
            }
            return .close
        case .rightDown(let point):
            pressIsTracked = false
            pressIsDrag = false
            return (anchor.map { Self.rect($0, contains: point) } ?? false) ? .keepOpen : .close
        }
    }
}

/// Lets one physical click on the menu bar icon toggle the panel once, however many times
/// the system reports it.
public struct PanelToggleGate: Sendable {
    private let minimumInterval: TimeInterval
    private var lastAllowed: TimeInterval?

    public init(minimumInterval: TimeInterval = 0.25) {
        self.minimumInterval = minimumInterval
    }

    /// `time` is any monotonic clock in seconds.
    public mutating func allow(at time: TimeInterval) -> Bool {
        if let lastAllowed, time - lastAllowed < minimumInterval, time >= lastAllowed {
            return false
        }
        lastAllowed = time
        return true
    }
}
