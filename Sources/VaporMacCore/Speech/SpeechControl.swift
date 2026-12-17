// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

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
    /// The audio input stopped by itself: a device went away or the engine failed.
    case captureLost
}

/// Why the composer that owns a recording can no longer show it.
public enum SpeechTeardown: String, Sendable, Equatable {
    /// The composer left the screen: its view was removed or its window closed.
    case ownerGone
    /// The owner's window is no longer the key window: the popover closed, the app was
    /// hidden or left the front, or another window took the keyboard.
    case focusLost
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
/// pausing, typing pausing, teardown, and elapsed time that stops while paused.
public struct SpeechControl: Sendable, Equatable {
    public private(set) var phase: SpeechPhase = .idle
    /// Set while `processing`: the recording ends when the text arrives.
    public private(set) var finishesAfterProcessing = false
    /// The recording was started by holding Right Option. Its words go into the text as
    /// they are recognised, and releasing the key ends it.
    public private(set) var isHold = false
    /// Per-take permission to keep listening after a change of focus. It can only be
    /// given to an open microphone and never to a press-and-hold gesture.
    public private(set) var continuesInBackground = false

    public mutating func setBackgroundRecording(_ enabled: Bool) {
        guard phase == .listening, !isHold else { return }
        continuesInBackground = enabled
    }
    /// Send the prompt once the text from this pause is in.
    public private(set) var sendsAfterInsert = false
    public private(set) var lastPauseReason: SpeechPauseReason?
    public private(set) var failure: String?
    /// Words put into the text by the last pause, for the announcement.
    public private(set) var insertedWords = 0
    private var hasInserted = false
    private var accumulated: TimeInterval = 0
    private var listeningSince: Date?

    public init() {}

    /// True while the control says the microphone is open. The menu bar mark shows when
    /// this or the engine's own capture state says so.
    public var isMicrophoneOpen: Bool { phase == .listening }

    /// A recording is open in the composer: starting, listening, paused, or between the two.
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

    /// A click on the control or Command-Shift-C.
    public mutating func press(at now: Date) -> SpeechEffect {
        switch phase {
        case .idle, .failed:
            begin(hold: false, fresh: true)
            return .startEngine
        case .arming:
            // A second press before the microphone opened cancels the start.
            return cancelArming()
        case .listening:
            return pause(.toggle, at: now)
        case .paused:
            begin(hold: false, fresh: false)
            return .startEngine
        case .processing:
            return .none
        }
    }

    /// Right Option held alone past the delay. A hold starts its own recording, so it does
    /// nothing while a toggled recording is open.
    public mutating func holdBegan() -> SpeechEffect {
        switch phase {
        case .idle, .failed:
            begin(hold: true, fresh: true)
            return .startEngine
        case .arming, .listening, .paused, .processing:
            return .none
        }
    }

    /// Right Option released. `send` is true when Return was pressed during the hold.
    /// Release always ends a hold.
    public mutating func holdEnded(send: Bool, at now: Date) -> SpeechEffect {
        guard isHold else { return .none }
        switch phase {
        case .arming:
            return cancelArming()
        case .listening:
            let effect = pause(.holdRelease, at: now)
            sendsAfterInsert = send
            finishesAfterProcessing = true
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
        // Escape before the microphone opens cancels the start.
        if phase == .arming { return (true, cancelArming()) }
        guard phase == .listening else { return (false, .none) }
        return (true, pause(.escape, at: now))
    }

    /// A key that changes the text while the composer has focus.
    public mutating func typed(at now: Date) -> SpeechEffect {
        // Typing before the microphone opens cancels the start.
        if phase == .arming { return cancelArming() }
        guard phase == .listening, !continuesInBackground else { return .none }
        return pause(.typing, at: now)
    }

    /// Losing the composer always stops capture. Only an open microphone explicitly
    /// set to record in the background survives a change of focus. While the
    /// system asks for microphone access, the alert itself takes the keyboard, so only the
    /// owner's removal cancels then; the app checks the owner again before the input opens.
    public mutating func teardown(_ reason: SpeechTeardown, awaitingPermission: Bool, at now: Date) -> SpeechEffect {
        switch phase {
        case .listening:
            if reason == .focusLost, continuesInBackground { return .none }
            return pause(.focusLost, at: now)
        case .arming:
            if awaitingPermission, reason == .focusLost { return .none }
            return cancelArming()
        case .idle, .paused, .processing, .failed:
            return .none
        }
    }

    /// The audio input stopped without being asked to.
    public mutating func captureLost(at now: Date) -> SpeechEffect {
        guard phase == .listening else { return .none }
        let effect = pause(.captureLost, at: now)
        // A lost input ends the hold. Ignore a later key release, including
        // any request to send it, and keep toggled recordings resumable.
        finishesAfterProcessing = isHold
        return effect
    }

    /// Command-Return or the send button. Returns whether the prompt may be sent now; if not,
    /// it is sent once the spoken text is in.
    public mutating func send(at now: Date) -> (sendsNow: Bool, effect: SpeechEffect) {
        switch phase {
        case .listening:
            let effect = pause(.send, at: now)
            sendsAfterInsert = true
            finishesAfterProcessing = true
            return (false, effect)
        case .processing:
            // The last words are being recognised: send them with the rest.
            sendsAfterInsert = true
            finishesAfterProcessing = true
            return (false, .none)
        case .paused:
            reset()
            return (true, .none)
        case .arming:
            reset()
            return (true, .cancelStart)
        case .idle, .failed:
            return (true, .none)
        }
    }

    /// The Done control: the recording ends with what is in the text.
    public mutating func finish(at now: Date) -> SpeechEffect {
        switch phase {
        case .listening:
            let effect = pause(.toggle, at: now)
            finishesAfterProcessing = true
            return effect
        case .paused, .failed:
            reset()
            return .none
        case .arming:
            reset()
            return .cancelStart
        case .idle, .processing:
            return .none
        }
    }

    /// The engine finished recognising after a pause. A failure with no text leaves the text
    /// untouched. A requested send survives every outcome, so the app sends or says why not.
    public mutating func transcribed(_ text: String, error: String?) -> SpeechEffect {
        guard phase == .processing else { return .none }
        let words = SpeechControl.wordCount(text)
        let sends = sendsAfterInsert
        if words == 0, let error, !hasInserted {
            reset()
            phase = .failed
            failure = error
            sendsAfterInsert = sends
            return .none
        }
        failure = error
        if words > 0 { hasInserted = true }
        insertedWords = words
        if finishesAfterProcessing {
            let wasHold = isHold
            reset()
            isHold = wasHold
            insertedWords = words
            sendsAfterInsert = sends
        } else {
            phase = .paused
        }
        return words > 0 ? .insert(text) : .none
    }

    /// Clear a resolved failure without losing a paused recording.
    public mutating func dismiss() {
        if phase == .failed { reset() }
        else if phase == .paused { failure = nil }
    }

    /// Clears the send request once the app has sent or said why not.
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

    private mutating func cancelArming() -> SpeechEffect {
        if hasInserted {
            phase = .paused
        } else {
            reset()
        }
        return .cancelStart
    }

    private mutating func pause(_ reason: SpeechPauseReason, at now: Date) -> SpeechEffect {
        continuesInBackground = false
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
///
/// The lines that name the dictation shortcut are in `KeyChord.swift`, in VaporMacCore: this
/// module is linked by the speech service alone and has no shortcut list.
public enum SpeechControlWords {
    public static let starting = "Starting…"
    public static let microphoneOff = "Microphone access is off"
    /// The size of the speech recognition download, as its manifest pins it (632,165,199 bytes).
    public static let downloadNotice = "Speech recognition needs a one-time 632 MB download."
    public static let downloadAction = "Download"
    public static let downloading = "Downloading speech recognition…"
    public static let ready = "Dictation is ready."
    public static let microphoneUnavailable = "The microphone could not start."
    public static let microphoneStopped = "The microphone stopped."
    public static let nothingToSend = "Nothing to send: no speech was recognised."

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
        case .idle, .failed: return "Dictate"
        case .arming: return "Cancel dictation"
        case .listening: return "Pause dictation"
        case .paused: return "Resume dictation"
        case .processing: return "Dictation"
        }
    }

    /// The control's accessibility value: its state in words, with the elapsed time. The
    /// shortcut is the hint, so it is read once.
    public static func value(_ control: SpeechControl, at now: Date) -> String {
        let time = spokenDuration(control.elapsed(at: now))
        switch control.phase {
        case .idle: return "Not listening"
        case .arming: return "Starting"
        case .listening: return "Listening, \(time)"
        case .paused: return "Paused, \(time)"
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

    /// What to announce when the state changes from `old` to `new`, or nil.
    ///
    /// Listening is never announced: VoiceOver would speak the word into the open
    /// microphone, and macOS gives no signal when an announcement has finished, so waiting
    /// for it before opening the input cannot be done reliably. The control's value says
    /// "Listening", and the pause that follows is announced.
    public static func announcement(from old: SpeechControl, to new: SpeechControl) -> String? {
        guard old.phase != new.phase else { return nil }
        switch new.phase {
        case .paused:
            let words = new.insertedWords
            return "Paused, \(words) word\(words == 1 ? "" : "s") inserted"
        case .idle:
            return old.phase == .processing || old.phase == .paused ? "Finished" : nil
        case .failed:
            return "Recording failed: \(sentenceCaseLowered(new.failure ?? "Dictation stopped"))"
        case .listening, .processing, .arming:
            return nil
        }
    }

    /// Lowers only the first letter, so units and names keep their case ("632 MB").
    private static func sentenceCaseLowered(_ text: String) -> String {
        guard let first = text.first else { return text }
        return first.lowercased() + text.dropFirst()
    }
}

/// How a VoiceOver user learns that the microphone opened. A spoken announcement would be
/// recorded, and macOS gives no signal when one ends, so a short sound plays and finishes
/// before the input opens.
public enum SpeechStartCue: Equatable, Sendable {
    case open
    case soundThenOpen

    public static func plan(voiceOverRunning: Bool) -> SpeechStartCue {
        voiceOverRunning ? .soundThenOpen : .open
    }
}
