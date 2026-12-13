// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// A gesture owns its permission response. Leaving the app invalidates even a hands-free
/// request unless the microphone was already open. Nothing restarts on foregrounding.
public struct MobileRecording: Sendable, Equatable {
    public enum Mode: Sendable { case hold, handsFree }
    public private(set) var id: UUID?
    public private(set) var mode: Mode?
    public private(set) var startedAt: Date?
    public var mayContinueInBackground: Bool { mode == .handsFree && startedAt != nil }

    public init() {}

    public mutating func request(_ mode: Mode, foreground: Bool) -> UUID? {
        guard id == nil, foreground else { return nil }
        let id = UUID()
        self.id = id
        self.mode = mode
        return id
    }

    public func canOpen(_ request: UUID, foreground: Bool) -> Bool {
        request == id && startedAt == nil && foreground
    }

    public mutating func started(at date: Date) {
        if id != nil { startedAt = date }
    }

    public mutating func end() { self = Self() }
}
