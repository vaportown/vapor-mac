// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AVFoundation
import Foundation

/// The microphone and a native media preview share the process audio session.
/// A recording can take it from a preview, but playback must never interrupt capture.
@MainActor
package final class MediaAudioSession {
    package static let shared = MediaAudioSession()

    package enum Unavailable: Error {
        case recording, preview, expired
    }

    private weak var recorder: AnyObject?
    private var preview: (id: UUID, stop: () -> Void)?

    func beginRecording(_ owner: AnyObject) throws {
        guard recorder == nil else { throw Unavailable.recording }
        recorder = owner
        if let previous = preview {
            previous.stop()
            endPreview(previous.id)
        }
    }

    func endRecording(_ owner: AnyObject) {
        if recorder === owner { recorder = nil }
    }

    /// AVKit reports the first play request. Preparing a paused preview must leave other apps audible.
    package func beginPreview(video: Bool, stop: @escaping @MainActor () -> Void) throws -> UUID {
        guard recorder == nil else { throw Unavailable.recording }
        guard preview == nil else { throw Unavailable.preview }
        #if os(iOS)
        try AVAudioSession.sharedInstance().setCategory(.playback, mode: video ? .moviePlayback : .default)
        #endif
        let id = UUID()
        preview = (id, stop)
        return id
    }

    package func activatePreview(_ id: UUID) throws {
        guard preview?.id == id else { throw Unavailable.expired }
        #if os(iOS)
        try AVAudioSession.sharedInstance().setActive(true)
        #endif
    }

    package func endPreview(_ id: UUID) {
        guard preview?.id == id else { return }
        preview = nil
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }
}
