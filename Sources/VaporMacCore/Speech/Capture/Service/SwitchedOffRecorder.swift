// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

// The recorder the shipped speech service drives while capture is switched off. It holds no
// capture, source, file system, or path: every start is refused with `switchedOff`, and
// nothing else has a recording to act on. `CaptureRecorder` over `ChunkedCapture` replaces it
// only when capture is switched on, which needs the real key store and the checks on a real Mac.

public final class SwitchedOffRecorder: SpeechServiceRecorder {
    public init() {}

    public var status: SpeechRecordingStatus? { nil }

    public func start(id: String, mode: RecordingMode) -> SpeechRefusal? { .switchedOff }

    public func pause(_ reason: RecordingPauseReason) -> SpeechRefusal? { .noRecording }

    public func resume() -> SpeechRefusal? { .noRecording }

    public func finish() -> SpeechRefusal? { .noRecording }

    public func pump() {}

    public func shutdown(_ departure: AppDeparture?) {}
}
