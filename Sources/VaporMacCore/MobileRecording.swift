// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// A gesture owns its permission response. Leaving the app invalidates even a hands-free
/// request unless the microphone was already open. Nothing restarts on foregrounding.
public struct MobileRecording: Sendable, Equatable {
    public enum Mode: Sendable { case hold, handsFree }
    public enum Phase: Sendable { case idle, preparing, listening, finishing }

    /// A read of system access has no side effects. An earlier grant cannot override revocation.
    public enum Access: Sendable {
        case undetermined, granted, denied, unknown

        public var mayStart: Bool { self == .undetermined || self == .granted }
        public var hint: String {
            switch self {
            case .undetermined: "Record keeps the mic on when you switch apps or lock the screen."
            case .granted: "Microphone access is on. Record continues in other apps and on the lock screen."
            case .denied: "Microphone access is off. Turn it on in Settings for dictation and meetings."
            case .unknown: "Couldn’t check microphone access. Check Settings for dictation and meetings."
            }
        }
    }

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

    public func canOpen(_ request: UUID, foreground: Bool, granted: Bool, access: Access) -> Bool {
        granted && access == .granted && canOpen(request, foreground: foreground)
    }

    /// Recognition may continue long after the last sample. Only the audio tap signals listening.
    public func phase(capturing: Bool, finishing: Bool) -> Phase {
        if finishing { return .finishing }
        guard id != nil else { return .idle }
        if capturing { return .listening }
        return startedAt == nil ? .preparing : .finishing
    }

    public mutating func started(at date: Date) {
        if id != nil { startedAt = date }
    }

    public mutating func end() { self = Self() }
}
