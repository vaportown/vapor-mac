import Foundation

// The speech control in a composer: its states, what each press, key, and engine result
// does, and the words assistive technology reads for it. Kept apart from AppKit and the
// speech engine so every rule can be tested on Linux.

/// The state the speech control shows. Exactly one at a time.
public enum SpeechPhase: String, Sendable, Equatable, CaseIterable {
    /// No recording open in this composer.
    case idle
    /// Asking for the microphone or starting the engine.
    case arming
    /// The microphone is open.
    case listening
    /// The microphone is closed and what was said is in the text.
    case paused
    /// The microphone is closed and the last words are being recognised.
    case processing
    /// Capture could not start, or nothing was captured.
    case failed
}

/// Why listening paused. Typing and Escape pause from the keyboard; a release ends a hold.
public enum SpeechPauseReason: String, Sendable, Equatable {
    case toggle
    case typing
    case escape
    case holdRelease
    case focusLost
    case send
}

/// What the app must do after an event. The machine never touches the engine itself.
public enum SpeechEffect: Sendable, Equatable {
    case none
    /// Ask for the microphone if needed, then start the engine and report `started` or `startFailed`.
    case startEngine
    /// Stop the engine, recognise the tail, and report `transcribed`.
    case stopEngine
    /// Stop a start that has not finished.
    case cancelStart
    /// Put the text in the composer at the recording's anchor.
    case insert(String)
}

/// The speech control's state machine.
///
/// Covers the six states, the shortcut toggling listen, pause, and resume, Escape
/// pausing, typing pausing, and elapsed time that stops while paused.
public struct SpeechControl: Sendable, Equatable {
    /// Hold to talk finishes the recording on release when it is shorter than this.
    public static let holdFinishLimit: TimeInterval = 120

    public private(set) var phase: SpeechPhase = .idle
    /// Set while `processing`: where the machine goes when the text arrives.
    public private(set) var finishesAfterProcessing = false
    /// The recording was started or resumed by holding Right Option.
    public private(set) var isHold = false
    /// Send the prompt once the text from this pause is in.
    public private(set) var sendsAfterInsert = false
    public private(set) var lastPauseReason: SpeechPauseReason?
    public private(set) var failure: String?
    /// Words put into the text by this recording, for the announcement.
    public private(set) var insertedWords = 0
    private var hasInserted = false
    private var accumulated: TimeInterval = 0
    private var listeningSince: Date?

    public init() {}

    /// True while the microphone is open. The menu bar mark follows this.
    public var isMicrophoneOpen: Bool { phase == .listening }

    /// A recording is open in the composer: listening, paused, or between the two.
    public var isRecordingOpen: Bool {
        switch phase {
        case .arming, .listening, .paused, .processing: return true
        case .idle, .failed: return false
        }
    }

    /// Speech time so far. It does not advance while paused or processing.
    public func elapsed(at now: Date) -> TimeInterval {
        guard let listeningSince else { return accumulated }
        return accumulated + max(0, now.timeIntervalSince(listeningSince))
    }

    // MARK: Events

    /// A click on the control or Shift-Command-C.
    public mutating func press(at now: Date) -> SpeechEffect {
        switch phase {
        case .idle, .failed:
            begin(hold: false, fresh: true)
            return .startEngine
        case .arming:
            // A second press before the microphone opened cancels the start.
            phase = hasInserted ? .paused : .idle
            if phase == .idle { reset() }
            return .cancelStart
        case .listening:
            return pause(.toggle, at: now)
        case .paused:
            begin(hold: false, fresh: false)
            return .startEngine
        case .processing:
            return .none
        }
    }

    /// Right Option held alone past the delay.
    public mutating func holdBegan() -> SpeechEffect {
        switch phase {
        case .idle, .failed:
            begin(hold: true, fresh: true)
            return .startEngine
        case .paused:
            begin(hold: true, fresh: false)
            return .startEngine
        case .arming, .listening, .processing:
            return .none
        }
    }

    /// Right Option released. `send` is true when Return was pressed during the hold.
    public mutating func holdEnded(send: Bool, at now: Date) -> SpeechEffect {
        switch phase {
        case .arming where isHold:
            phase = hasInserted ? .paused : .idle
            if phase == .idle { reset() }
            return .cancelStart
        case .listening where isHold:
            let effect = pause(.holdRelease, at: now)
            sendsAfterInsert = send
            finishesAfterProcessing = elapsed(at: now) < Self.holdFinishLimit
            return effect
        default:
            return .none
        }
    }

    /// The engine opened the microphone.
    public mutating func started(at now: Date) {
        guard phase == .arming else { return }
        phase = .listening
        listeningSince = now
        failure = nil
    }

    /// The engine or the permission refused to start.
    public mutating func startFailed(_ reason: String) {
        guard phase == .arming else { return }
        if hasInserted {
            // Text from this recording is in the composer: never fail the whole of it.
            phase = .paused
            failure = reason
        } else {
            reset()
            phase = .failed
            failure = reason
        }
    }

    /// Escape. Returns true when it paused listening; otherwise Escape does what it did before.
    public mutating func escape(at now: Date) -> (consumed: Bool, effect: SpeechEffect) {
        guard phase == .listening else { return (false, .none) }
        return (true, pause(.escape, at: now))
    }

    /// A key that changes the text while the composer has focus.
    public mutating func typed(at now: Date) -> SpeechEffect {
        guard phase == .listening else { return .none }
        return pause(.typing, at: now)
    }

    /// The composer's window lost the keyboard or closed. There is no floating bar yet,
    /// so listening never continues out of sight.
    public mutating func focusLost(at now: Date) -> SpeechEffect {
        guard phase == .listening else { return .none }
        return pause(.focusLost, at: now)
    }

    /// Command-Return. Listening pauses and sends once the text is in; paused finishes.
    public mutating func send(at now: Date) -> (sendsNow: Bool, effect: SpeechEffect) {
        switch phase {
        case .listening:
            let effect = pause(.send, at: now)
            sendsAfterInsert = true
            finishesAfterProcessing = true
            return (false, effect)
        case .paused:
            reset()
            return (true, .none)
        case .arming:
            reset()
            return (true, .cancelStart)
        case .idle, .failed, .processing:
            return (phase != .processing, .none)
        }
    }

    /// The Done control: the recording ends with what is in the text.
    public mutating func finish(at now: Date) -> SpeechEffect {
        switch phase {
        case .listening:
            let effect = pause(.toggle, at: now)
            finishesAfterProcessing = true
            return effect
        case .paused:
            reset()
            return .none
        case .arming:
            reset()
            return .cancelStart
        case .failed:
            reset()
            return .none
        case .idle, .processing:
            return .none
        }
    }

    /// The engine finished recognising after a pause. A failure with no text leaves the text untouched.
    public mutating func transcribed(_ text: String, error: String?) -> SpeechEffect {
        guard phase == .processing else { return .none }
        let words = SpeechControl.wordCount(text)
        if words == 0, let error, !hasInserted {
            reset()
            phase = .failed
            failure = error
            return .none
        }
        failure = error
        if words > 0 {
            hasInserted = true
            insertedWords = words
        } else {
            insertedWords = 0
        }
        if finishesAfterProcessing {
            let sends = sendsAfterInsert
            reset()
            sendsAfterInsert = sends
        } else {
            phase = .paused
        }
        return words > 0 ? .insert(text) : .none
    }

    /// The person dismissed a failure.
    public mutating func dismiss() {
        if phase == .failed { reset() }
    }

    /// Clears the send request once the app has sent.
    public mutating func sendHandled() {
        sendsAfterInsert = false
    }

    // MARK: Private

    private mutating func begin(hold: Bool, fresh: Bool) {
        if fresh { reset() }
        phase = .arming
        isHold = hold
        sendsAfterInsert = false
        finishesAfterProcessing = false
        failure = nil
    }

    private mutating func pause(_ reason: SpeechPauseReason, at now: Date) -> SpeechEffect {
        accumulated = elapsed(at: now)
        listeningSince = nil
        phase = .processing
        lastPauseReason = reason
        finishesAfterProcessing = false
        return .stopEngine
    }

    private mutating func reset() {
        self = SpeechControl()
    }

    static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
    }
}

// MARK: - Words

/// What the control says: its label, its value, its tooltip, and announcements of each change.
public enum SpeechControlWords {
    public static let shortcutSymbols = "⇧⌘C"
    public static let shortcutSpoken = "Command-Shift-C"
    public static let idleTooltip = "Dictate (⇧⌘C). Hold Right Option to talk."
    public static let microphoneOff = "Microphone access is off"
    public static let downloadNotice = "Speech recognition needs a one-time 630 MB download."
    public static let downloadAction = "Download"
    public static let downloading = "Downloading speech recognition…"
    public static let ready = "Dictation is ready."
    public static let microphoneUnavailable = "The microphone could not start."

    /// `0:42`, then `1:02:13`.
    public static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }

    /// Elapsed time in words for VoiceOver: "42 seconds", "1 minute 5 seconds".
    public static func spokenDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        var parts: [String] = []
        if hours > 0 { parts.append(unit(hours, "hour")) }
        if minutes > 0 { parts.append(unit(minutes, "minute")) }
        if secs > 0 || parts.isEmpty { parts.append(unit(secs, "second")) }
        return parts.joined(separator: " ")
    }

    private static func unit(_ value: Int, _ name: String) -> String {
        "\(value) \(name)\(value == 1 ? "" : "s")"
    }

    /// The control's accessibility label: what a press does.
    public static func label(_ control: SpeechControl) -> String {
        switch control.phase {
        case .idle, .failed, .arming: return "Dictate"
        case .listening: return "Pause dictation"
        case .paused: return "Resume dictation"
        case .processing: return "Dictation"
        }
    }

    /// The control's accessibility value: its state in words, with the elapsed time.
    public static func value(_ control: SpeechControl, at now: Date) -> String {
        let time = spokenDuration(control.elapsed(at: now))
        switch control.phase {
        case .idle: return "Not listening, \(shortcutSpoken)"
        case .arming: return "Starting"
        case .listening: return "Listening, \(time), \(shortcutSpoken)"
        case .paused: return "Paused, \(time), \(shortcutSpoken)"
        case .processing: return "Finishing"
        case .failed: return "Failed: \(control.failure ?? "dictation stopped")"
        }
    }

    /// The menu item's title for the state.
    public static func menuTitle(_ control: SpeechControl) -> String {
        switch control.phase {
        case .listening: return "Pause Dictation"
        case .paused: return "Resume Dictation"
        case .idle, .failed, .arming, .processing: return "Dictate"
        }
    }

    /// What to announce when the state changes from `old` to `new`, or nil for no change.
    public static func announcement(from old: SpeechControl, to new: SpeechControl) -> String? {
        guard old.phase != new.phase else { return nil }
        switch new.phase {
        case .listening: return "Listening"
        case .paused:
            let words = new.insertedWords
            return "Paused, \(words) word\(words == 1 ? "" : "s") inserted"
        case .processing: return nil
        case .idle:
            return old.phase == .processing || old.phase == .paused ? "Finished" : nil
        case .failed: return "Recording failed: \((new.failure ?? "dictation stopped").lowercased())"
        case .arming: return nil
        }
    }
}
