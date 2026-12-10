// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

// What turns a finished prompt recording into words, for push-to-talk in the speech service.
// The service's transport calls it off the core's rules and hands its result back to
// `SpeechServiceCore.recognized`. The recogniser reads the recording from its folder, which
// the recorder released at `finish`.
//
// The shipped service has none (`NoSpeechRecognizer`): capture is switched off, so no prompt
// recording ever finishes there. The recogniser over the recording's sealed chunks arrives
// with the key store that opens them, before capture is switched on.

/// Recognises a finished recording.
public protocol SpeechServiceRecognizer: AnyObject {
    /// Calls `completion` once, on any thread, with the recording's words, or nil when none
    /// could be recognised.
    func recognize(recording: String, completion: @escaping @Sendable (String?) -> Void)
}

/// No recogniser: every recording has no words.
public final class NoSpeechRecognizer: SpeechServiceRecognizer {
    public init() {}

    public func recognize(recording: String, completion: @escaping @Sendable (String?) -> Void) {
        completion(nil)
    }
}
