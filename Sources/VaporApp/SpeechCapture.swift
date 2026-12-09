import AVFoundation
import Foundation
import Observation
import VaporML

/// The audio input behind the speech control. The store opens and closes it; tests use a
/// fake so every route can be checked without a microphone.
@MainActor
protocol SpeechCapture: AnyObject {
    /// True while the audio input is held. The menu bar mark follows this.
    var isCapturing: Bool { get }
    /// The newest 50 ms peaks, 0 to 1.
    var levels: [Float] { get }
    var onTranscript: ((_ committed: String, _ preview: String) -> Void)? { get set }
    /// The input stopped without being asked to.
    var onCaptureLost: (() -> Void)? { get set }
    /// `isCapturing` changed.
    var onCapturingChange: (() -> Void)? { get set }
    func start() throws
    /// Releases the input at once.
    func stop()
    /// Releases the input if it is still held, then recognises what is left.
    func finish(keepRecoveryFile: Bool) async -> (text: String, error: String?)
}

/// What the store needs from the system to start dictation.
@MainActor
struct SpeechServices {
    var makeCapture: @MainActor () -> SpeechCapture
    var modelAvailable: @MainActor () -> Bool
    var isAuthorized: @MainActor () -> Bool
    var requestAccess: @MainActor () async -> Bool

    static let live = SpeechServices(
        makeCapture: { EngineSpeechCapture() },
        modelAvailable: { NativeSpeechBackend.isAvailable() },
        isAuthorized: { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized },
        requestAccess: { await AVCaptureDevice.requestAccess(for: .audio) }
    )
}

/// The on-device engine as a `SpeechCapture`.
@MainActor
final class EngineSpeechCapture: SpeechCapture {
    private let engine = RealtimeDictationEngine(backend: NativeSpeechBackend.current())

    var onTranscript: ((String, String) -> Void)? {
        didSet {
            let forward = onTranscript
            engine.onTranscriptUpdate = { committed, preview in forward?(committed, preview) }
        }
    }

    var onCaptureLost: (() -> Void)? {
        didSet {
            let forward = onCaptureLost
            engine.onCaptureLost = { forward?() }
        }
    }

    var onCapturingChange: (() -> Void)?

    var isCapturing: Bool { engine.isCapturingAudio }
    var levels: [Float] { engine.waveformLevels }

    init() {
        track()
    }

    /// Reports every change of the engine's capture flag, which drops the moment the
    /// hardware stops, before recognition of the tail.
    private func track() {
        withObservationTracking {
            _ = engine.isCapturingAudio
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.onCapturingChange?()
                self.track()
            }
        }
    }

    func start() throws {
        try engine.startMicrophoneCapture()
    }

    func stop() {
        engine.stopCapture()
    }

    func finish(keepRecoveryFile: Bool) async -> (text: String, error: String?) {
        let text = await engine.finishRecording(keepRecoveryFile: keepRecoveryFile)
        return (text, engine.lastError)
    }
}
