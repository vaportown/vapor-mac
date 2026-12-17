// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AVFoundation
import AppKit
import Foundation
import Observation
import VaporML
import VaporMacCore

/// The audio input behind the speech control. The store opens and closes it; tests use a
/// fake so every route can be checked without a microphone.
@MainActor
protocol SpeechCapture: AnyObject {
    /// True while the audio input is held. The menu bar mark follows this.
    var isCapturing: Bool { get }
    /// The newest 50 ms peaks, 0 to 1.
    var levels: [Float] { get }
    var lowInputLevel: Bool { get }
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
    var afterDraftSave: (@MainActor () -> Void)? { get }
}

extension SpeechCapture {
    var lowInputLevel: Bool { false }
    var afterDraftSave: (@MainActor () -> Void)? { nil }
}

/// What the store needs from the system to start dictation.
@MainActor
struct SpeechServices {
    var makeCapture: @MainActor (SpeechKeywordVocabulary) -> SpeechCapture
    var modelAvailable: @MainActor () -> Bool
    var checkAuthorization: @MainActor (@escaping @MainActor (PermissionStatus) -> Void) -> Void
    var requestAccess: @MainActor () async -> Bool
    var isVoiceOverRunning: @MainActor () -> Bool = { false }
    /// Plays the start sound and calls back once it has finished.
    var playStartCue: @MainActor (@escaping @MainActor () -> Void) -> Void = { $0() }
    /// The start sound counts as finished after this if its callback never arrives.
    var startCueFallback: Duration = .seconds(2)
    /// How often, and for how long, a start re-checks a window that is not yet on screen.
    var ownerRecheckInterval: Duration = .milliseconds(30)
    var ownerRecheckLimit: Duration = .milliseconds(300)
    /// The clock behind the two timed waits: time since an arbitrary origin, and a sleep.
    /// Tests use a clock they advance by hand.
    var clock = SpeechClock.live

    // The privacy service can stall. A serial queue keeps retries from tying up
    // more threads, and only the store can decide to request access or record.
    private static let authorizationQueue = DispatchQueue(label: "town.vapor.mac.speech.authorization", qos: .userInitiated)

    static func readAuthorization(_ read: @escaping @Sendable () -> PermissionStatus,
                                  reply: @escaping @MainActor (PermissionStatus) -> Void) {
        authorizationQueue.async {
            let status = read()
            DispatchQueue.main.async { reply(status) }
        }
    }

    static let live = SpeechServices(
        makeCapture: { EngineSpeechCapture(vocabulary: $0) },
        modelAvailable: { NativeSpeechBackend.isAvailable() },
        checkAuthorization: { reply in
            readAuthorization(PermissionCenter.microphoneStatus) { status in
                if PermissionCenter.shared.waiting(.microphone) || PermissionCenter.shared.status(.microphone) != status {
                    PermissionCenter.shared.refreshAfterActivation([.microphone])
                }
                reply(status)
            }
        },
        requestAccess: {
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            PermissionCenter.shared.refreshAfterActivation([.microphone])
            return granted
        },
        isVoiceOverRunning: { NSWorkspace.shared.isVoiceOverEnabled },
        playStartCue: { StartCuePlayer.shared.play(then: $0) }
    )
}

/// Plays the system's short start sound and reports when it has finished, with a margin for
/// the output device's tail, so the microphone never records it.
@MainActor
final class StartCuePlayer: NSObject, NSSoundDelegate {
    static let shared = StartCuePlayer()
    private var sound: NSSound?
    private var completion: (@MainActor () -> Void)?

    func play(then completion: @escaping @MainActor () -> Void) {
        finish()
        guard let sound = NSSound(named: "Tink")?.copy() as? NSSound else {
            completion()
            return
        }
        self.completion = completion
        self.sound = sound
        sound.delegate = self
        guard sound.play() else {
            finish()
            return
        }
    }

    nonisolated func sound(_ sound: NSSound, didFinishPlaying flag: Bool) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            self.finish()
        }
    }

    private func finish() {
        sound?.delegate = nil
        sound = nil
        let done = completion
        completion = nil
        done?()
    }
}

/// The on-device engine as a `SpeechCapture`.
@MainActor
final class EngineSpeechCapture: SpeechCapture {
    private let engine: RealtimeDictationEngine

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
    var lowInputLevel: Bool { engine.lowInputLevel }

    init(vocabulary: SpeechKeywordVocabulary) {
        engine = RealtimeDictationEngine(backend: NativeSpeechBackend.current(vocabulary: vocabulary))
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

    private(set) var afterDraftSave: (@MainActor () -> Void)?

    func finish(keepRecoveryFile: Bool) async -> (text: String, error: String?) {
        let text = await engine.finishRecording(keepRecoveryFile: true)
        if !keepRecoveryFile, let delivery = engine.pendingDeliveryID {
            afterDraftSave = { [engine] in engine.acknowledgeDelivery(delivery) }
        }
        return (text, engine.lastError)
    }
}

/// What the owner check reads from a composer's window. The microphone may open only when
/// the window is key, ordered in, actually on a screen, and not fully covered.
struct SpeechOwnerWindow: Equatable {
    var identity: ObjectIdentifier?
    var isKey: Bool
    var isVisible: Bool
    var isUnoccluded: Bool
    var hasScreen: Bool

    var allowsCapture: Bool { isKey && isVisible && isUnoccluded && hasScreen }

    init(isKey: Bool, isVisible: Bool, isUnoccluded: Bool, hasScreen: Bool) {
        self.isKey = isKey
        self.isVisible = isVisible
        self.isUnoccluded = isUnoccluded
        self.hasScreen = hasScreen
    }

    @MainActor
    init(_ window: NSWindow?) {
        self.init(
            isKey: window?.isKeyWindow ?? false,
            isVisible: window?.isVisible ?? false,
            isUnoccluded: window?.occlusionState.contains(.visible) ?? false,
            hasScreen: window?.screen != nil
        )
        identity = window.map { ObjectIdentifier($0) }
    }
}

/// Time for the speech control's timed waits.
@MainActor
struct SpeechClock {
    var now: @MainActor () -> Duration
    var sleep: @MainActor (Duration) async -> Void

    static let live: SpeechClock = {
        let origin = ContinuousClock.now
        return SpeechClock(
            now: { ContinuousClock.now - origin },
            sleep: { try? await Task.sleep(for: $0) }
        )
    }()
}
