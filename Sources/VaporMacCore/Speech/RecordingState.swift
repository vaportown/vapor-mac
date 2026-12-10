// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

// The lifecycle of one long recording, as a reducer over events. The composer's control
// (`SpeechControl`) says what the person sees in one composer; this says what happens to the
// recording itself across pauses, interruptions, a crash, and recovery. The same events are
// the lines of the recording's manifest, so replaying the manifest runs this reducer.

/// Where a recording is in its life.
public enum RecordingPhase: String, Sendable, Equatable, CaseIterable {
    /// The microphone is open and pieces of audio are written.
    case listening
    /// The microphone is closed; the recording can resume.
    case paused
    /// The microphone is closed for good; what is left is being recognised.
    case processing
    /// Every required step ran. A step that failed is listed, never the whole recording.
    case done
    /// The process that owned the recording went away while it was open.
    case interrupted
    /// The person chose to recover an interrupted recording; recognition is re-run.
    case recovering
    /// The person discarded the recording.
    case discarded
    /// Capture could not start, or stopped before any audio reached the disk: nothing was kept.
    case failed

    /// No event changes a recording in one of these phases.
    public var isFinal: Bool {
        switch self {
        case .done, .discarded, .failed: return true
        case .listening, .paused, .processing, .interrupted, .recovering: return false
        }
    }
}

/// Why a recording paused. The person's own gestures and the interruptions that pause a
/// recording with a reason the person sees.
public enum RecordingPauseReason: String, Sendable, Equatable, CaseIterable {
    // The person's gestures.
    case toggle
    case typing
    case escape
    case holdRelease
    case send
    case focusLost
    // Interruptions. None of them resumes by itself.
    case call
    case microphoneTaken
    case sleep
    case microphoneDisconnected
    /// The audio devices changed (a microphone or headphones plugged in or out): the input
    /// stopped, and the person resumes on whatever input is there then.
    case deviceChanged
    case diskLow
    /// Written by builds before the speech service told a quit from a loss; still read, never
    /// written.
    case appClosed
    case captureLost
    /// A recovered recording continues as paused.
    case recovered
    /// Vapor quit while the recording was open, and said so first.
    case vaporQuit
    /// Vapor went away without saying so: killed, crashed, or force quit.
    case vaporQuitUnexpectedly
    /// The system stopped the speech service holding the recording before Vapor said goodbye:
    /// at logout or shutdown, say. Whether Vapor itself was quitting is not known.
    case serviceStopped
    /// The person switched to another user on this Mac.
    case sessionSwitched

    /// True for a pause the person did not ask for.
    public var isInterruption: Bool {
        switch self {
        case .toggle, .typing, .escape, .holdRelease, .send, .focusLost, .recovered: return false
        case .call, .microphoneTaken, .sleep, .microphoneDisconnected, .deviceChanged, .diskLow, .appClosed, .captureLost,
             .vaporQuit, .vaporQuitUnexpectedly, .serviceStopped, .sessionSwitched: return true
        }
    }
}

/// Something that happens to a recording.
public enum RecordingEvent: Sendable, Equatable {
    /// A piece of audio was closed at a cut, holding this many samples.
    case pieceClosed(samples: Int64)
    /// Listening paused, by the person or by an interruption.
    case pause(RecordingPauseReason)
    /// The person resumed. Only a gesture sends this.
    case resume
    /// The input moved to another microphone while listening; listening continues.
    case routeChanged
    /// Audio was lost while listening (the writer fell behind, or audio arrived after a
    /// pause was asked for): this many samples of time are in no piece. Listening continues.
    case gap(droppedSamples: Int64)
    /// Done, or Send: the microphone closes for good.
    case finish
    /// Recognition, speakers, and fixes finished; `failedSteps` lists any step that failed.
    case processed(failedSteps: [ProcessingStep])
    /// The person discarded the recording. `confirmed` is their answer to the question asked
    /// for a recording past `RecordingState.discardConfirmSamples`.
    case discard(confirmed: Bool)
    /// A scan at launch found the recording open with its owning process gone.
    case ownerGone
    /// The person chose Recover. `sameDevice` is false for a recording copied from another
    /// device, which may only be discarded.
    case recover(sameDevice: Bool)
    /// Recovery re-ran recognition; the recording continues as paused.
    case recovered
    /// Capture stopped with an error. `flushedSamples` is the audio of the open piece that
    /// reached the disk before it stopped.
    case captureFailed(flushedSamples: Int64)
}

/// The steps of processing that can fail on their own.
public enum ProcessingStep: String, Sendable, Equatable, CaseIterable {
    case recognition
    case speakers
    case fix
}

/// Why the reducer refused an event. A refused event changes nothing.
public enum RecordingRejection: Sendable, Equatable {
    /// The event has no meaning in this phase.
    case notInPhase(RecordingPhase)
    /// Discarding this much speech needs the person's confirmation.
    case needsConfirmation
    /// A recording from another device is never recovered here.
    case otherDevice
}

/// A recording's state and the reducer that moves it.
public struct RecordingState: Sendable, Equatable {
    /// Discarding more than this much speech asks first.
    public static let discardConfirmSeconds: Int64 = 30

    public private(set) var phase: RecordingPhase
    /// Samples captured so far: the recording's speech time. Pauses add nothing.
    public private(set) var speechSamples: Int64 = 0
    /// The reason of the last pause, shown while paused.
    public private(set) var pauseReason: RecordingPauseReason?
    /// Microphone changes recorded while listening.
    public private(set) var routeChanges = 0
    /// Samples of time lost in gaps while listening.
    public private(set) var droppedSamples: Int64 = 0
    /// Gaps recorded while listening.
    public private(set) var gaps = 0
    /// Steps of processing that failed; the recording is still done.
    public private(set) var failedSteps: [ProcessingStep] = []
    /// The phase the recording was in when its owner went away.
    public private(set) var interruptedFrom: RecordingPhase?

    /// Samples a second, for the discard threshold.
    public private(set) var rate: Int64
    /// Audio flushed to disk before a capture failure that no piece line holds yet. One
    /// piece of at most this many samples may close while the recording is interrupted,
    /// recovering, or paused, and then this is zero.
    public private(set) var flushedUnrecorded: Int64 = 0

    /// A recording starts when its microphone opens.
    public init(rate: Int64 = 16_000) {
        phase = .listening
        self.rate = max(1, rate)
    }

    /// Samples past which a discard needs the person's confirmation.
    public var discardConfirmSamples: Int64 {
        let (samples, overflow) = Self.discardConfirmSeconds.multipliedReportingOverflow(by: rate)
        return overflow ? .max : samples
    }

    /// Sets the rate once a manifest has said it.
    mutating func setRate(_ rate: Int64) {
        self.rate = max(1, rate)
    }

    /// Adds a closed piece's samples whatever the phase. Replay uses it to keep a piece whose
    /// line verifies even when the line before it, which put the recording in this phase,
    /// was lost.
    mutating func absorb(samples: Int64) {
        guard samples > 0 else { return }
        let (sum, overflow) = speechSamples.addingReportingOverflow(samples)
        speechSamples = overflow ? .max : sum
    }

    /// Applies `event`, or returns why not and leaves the state unchanged.
    @discardableResult
    public mutating func apply(_ event: RecordingEvent) -> RecordingRejection? {
        switch (phase, event) {
        case (.listening, .pieceClosed(let samples)):
            guard samples > 0 else { return .notInPhase(phase) }
            absorb(samples: samples)
        case (.interrupted, .pieceClosed(let samples)), (.recovering, .pieceClosed(let samples)), (.paused, .pieceClosed(let samples)):
            // The audio flushed before a capture failure gets its piece after the failure.
            guard samples > 0, samples <= flushedUnrecorded else { return .notInPhase(phase) }
            absorb(samples: samples)
            flushedUnrecorded = 0
        case (.listening, .pause(let reason)):
            guard reason != .recovered else { return .notInPhase(phase) }
            phase = .paused
            pauseReason = reason
        case (.listening, .routeChanged):
            routeChanges += 1
        case (.listening, .gap(let dropped)):
            guard dropped > 0 else { return .notInPhase(phase) }
            let (sum, overflow) = droppedSamples.addingReportingOverflow(dropped)
            droppedSamples = overflow ? .max : sum
            gaps += 1
        case (.listening, .captureFailed(let flushed)):
            flushedUnrecorded = max(0, flushed)
            if flushed > 0 {
                // Audio of the open piece is on disk but in no piece line: recovery lists it.
                interruptedFrom = .listening
                phase = .interrupted
                pauseReason = .captureLost
            } else if speechSamples == 0 {
                phase = .failed
            } else {
                phase = .paused
                pauseReason = .captureLost
            }
        case (.paused, .resume):
            phase = .listening
            pauseReason = nil
            flushedUnrecorded = 0
        case (.listening, .finish), (.paused, .finish):
            phase = .processing
        case (.processing, .processed(let steps)):
            phase = .done
            failedSteps = steps
        case (.paused, .discard(let confirmed)), (.interrupted, .discard(let confirmed)):
            if speechSamples > discardConfirmSamples, !confirmed { return .needsConfirmation }
            phase = .discarded
        case (.listening, .ownerGone), (.paused, .ownerGone), (.processing, .ownerGone), (.recovering, .ownerGone):
            interruptedFrom = phase == .recovering ? interruptedFrom : phase
            phase = .interrupted
        case (.interrupted, .recover(let sameDevice)):
            guard sameDevice else { return .otherDevice }
            phase = .recovering
        case (.recovering, .recovered):
            // A recording that was already finishing goes back to finishing: a prompt that was
            // sent is never extended after a crash.
            if interruptedFrom == .processing {
                phase = .processing
            } else {
                phase = .paused
                pauseReason = .recovered
            }
        default:
            return .notInPhase(phase)
        }
        return nil
    }
}
