// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

// The speech service's recorder over chunked capture: one `ChunkedCapture` per recording,
// made by the caller's factory with the recording's mode. It is as switched off as capture
// itself: with the switch off, every start is refused before anything is touched.

public final class CaptureRecorder: SpeechServiceRecorder {
    private let makeCapture: (RecordingMode) -> ChunkedCapture
    private var capture: ChunkedCapture?
    private var id: String?
    private var mode: RecordingMode = .prompt
    private var finished: SpeechRecordingStatus?

    /// `makeCapture` gives a new capture for a recording of a mode, built with the service's
    /// file system, audio source, clock, disk, power, and events.
    public init(makeCapture: @escaping (RecordingMode) -> ChunkedCapture) {
        self.makeCapture = makeCapture
    }

    public var status: SpeechRecordingStatus? {
        if let finished { return finished }
        guard let capture, let id, let phase = capture.status.phase else { return nil }
        let state = capture.status
        let rate = capture.manifest?.rate ?? 16_000
        let samples = state.closedSamples + state.openSamples
        return SpeechRecordingStatus(id: id, mode: mode, phase: phase, reason: phase == .paused ? state.pauseReason : nil,
                                     speechMs: rate > 0 ? samples * 1000 / rate : 0, inputName: capture.inputName)
    }

    public func start(id: String, mode: RecordingMode) -> SpeechRefusal? {
        guard status?.isOpen != true else { return .busy }
        let capture = makeCapture(mode)
        do {
            try capture.start(id: id)
        } catch {
            return Self.refusal(error)
        }
        self.capture = capture
        self.id = id
        self.mode = mode
        finished = nil
        return nil
    }

    public func pause(_ reason: RecordingPauseReason) -> SpeechRefusal? {
        guard let capture, capture.status.phase == .listening else { return .notListening }
        capture.pause(reason)
        return capture.status.failure.map(Self.refusal)
    }

    public func resume() -> SpeechRefusal? {
        guard let capture else { return .noRecording }
        do {
            try capture.resume()
        } catch {
            return Self.refusal(error)
        }
        return nil
    }

    public func finish() -> SpeechRefusal? {
        guard let capture, status?.isOpen == true else { return .noRecording }
        capture.finish()
        if let failure = capture.status.failure { return Self.refusal(failure) }
        // The folder is released for the recogniser; the status stays until the next start.
        finished = status
        self.capture = nil
        return nil
    }

    public func pump() {
        capture?.pump()
    }

    public func shutdown(_ departure: AppDeparture?) {
        capture?.shutdown(departure)
    }

    private static func refusal(_ error: Error) -> SpeechRefusal {
        switch error as? CaptureError {
        case .switchedOff?: return .switchedOff
        case .diskLow?: return .diskLow
        case .notPaused?: return .notPaused
        default: return .failed
        }
    }
}
