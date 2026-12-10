// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

// The one mapping from a recording's state to what the composer's speech control shows.
// The recording, and so its manifest, is the source of truth; the control adds only what
// the engine is doing that the recording does not record: asking for the microphone before
// the recording exists, and recognising the last words after a pause.

/// What the engine is doing outside the recording's own state.
public struct SpeechEngineActivity: Sendable, Equatable, Hashable {
    /// Asking for the microphone or starting the engine, before the recording's first line.
    public var arming: Bool
    /// Recognising the words of the last pause, before they are shown.
    public var recognising: Bool

    public init(arming: Bool = false, recognising: Bool = false) {
        self.arming = arming
        self.recognising = recognising
    }
}

public enum RecordingControlMapping {
    /// The control's phase for `recording` (nil when no recording is open in the composer).
    public static func phase(_ recording: RecordingState?, engine: SpeechEngineActivity) -> SpeechPhase {
        guard let recording else { return engine.arming ? .arming : .idle }
        switch recording.phase {
        case .listening:
            return .listening
        case .paused:
            // Starting the engine again for a resume shows as starting, not as paused.
            if engine.arming { return .arming }
            return engine.recognising ? .processing : .paused
        case .processing, .recovering:
            return .processing
        case .failed:
            return .failed
        case .done, .discarded:
            return .idle
        case .interrupted:
            // An interrupted recording is offered by the recordings list, not by a composer.
            return .idle
        }
    }

    /// Elapsed speech time, from the recording's samples, never from the wall clock.
    public static func elapsedSeconds(_ recording: RecordingState) -> Int64 {
        recording.speechSamples / recording.rate
    }
}
