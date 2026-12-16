// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AVFoundation
import AVKit
import Combine
import SwiftUI
import VaporML
#if os(iOS)
import MediaPlayer
#endif

/// The preview owns its player until the person closes it, including while the system
/// shows the controls in full screen, Picture in Picture, or on the Lock Screen.
@MainActor @Observable
final class MediaPreviewPlayback {
    private let audio: MediaAudioSession
    private var owner: UUID?
    private var source: SelectedMediaSource?
    private(set) var player: AVPlayer?
    private(set) var video = false
    private(set) var message: String?

    init(audio: MediaAudioSession = .shared) { self.audio = audio }

    isolated deinit { close() }

    func prepare(_ selection: SelectedMediaSource) async {
        close()
        source = selection
        do {
            guard try await selection.asset.load(.isPlayable) else { throw CocoaError(.fileReadCorruptFile) }
            let tracks = try await selection.asset.loadTracks(withMediaType: .video)
            let video = !tracks.isEmpty
            guard source === selection, !Task.isCancelled else { return }
            owner = try audio.beginPreview(video: video) { [weak self] in self?.recording() }
            let item = AVPlayerItem(asset: selection.asset)
            #if os(iOS)
            // Keep local paths and draft text out of system playback metadata.
            item.nowPlayingInfo = [MPMediaItemPropertyTitle: video ? "Video preview" : "Audio preview"]
            #endif
            let player = AVPlayer(playerItem: item)
            player.allowsExternalPlayback = false
            player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
            self.video = video
            self.player = player
        } catch {
            guard source === selection, !Task.isCancelled else { return }
            switch error {
            case MediaAudioSession.Unavailable.recording: recording()
            case MediaAudioSession.Unavailable.preview:
                close()
                message = "Close the other media preview and choose this file again."
            default: failed()
            }
        }
    }

    func startAudio(for player: AVPlayer) {
        guard self.player === player, let owner else { return }
        do { try audio.activatePreview(owner) }
        catch {
            close()
            message = "Audio is unavailable. Close the preview and try again."
        }
    }

    private func recording() {
        close()
        message = "Finish recording before opening this preview."
    }

    func failed() {
        close()
        message = "Vapor couldn’t play this file. Check the format and choose it again."
    }

    func close() {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        source?.asset.cancelLoading()
        source = nil
        if let owner { audio.endPreview(owner) }
        owner = nil
        message = nil
    }
}

// spec[ref ui.surfaces.shared]
struct MediaPreviewView: View {
    let playback: MediaPreviewPlayback

    var body: some View {
        Group {
            if let player = playback.player, let item = player.currentItem {
                NativeMediaPlayer(player: player, video: playback.video)
                    .id(ObjectIdentifier(player))
                    .accessibilityLabel(playback.video ? "Video preview" : "Audio preview")
                    .onReceive(player.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main)
                        .map { $0 != .paused }.removeDuplicates()) { active in
                        if active, player.timeControlStatus != .paused { playback.startAudio(for: player) }
                    }
                    .onReceive(item.publisher(for: \.status).receive(on: DispatchQueue.main)) { status in
                        if status == .failed, playback.player === player { playback.failed() }
                    }
                    .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
                        .receive(on: DispatchQueue.main)) { _ in
                        if playback.player === player { playback.failed() }
                    }
            } else if let message = playback.message {
                Text(message).font(VaporFont.reading(13))
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// AVKit publishes Now Playing and owns its remote commands. AVPlayer handles
// interruptions and pauses on headphone removal without an automatic play request.
#if os(macOS)
package struct SelectedMediaPlayer: View {
    let source: SelectedMediaSource
    @State private var playback = MediaPreviewPlayback()

    package init(source: SelectedMediaSource) { self.source = source }

    package var body: some View {
        MediaPreviewView(playback: playback)
            .task(id: ObjectIdentifier(source)) { await playback.prepare(source) }
            .onDisappear { playback.close() }
    }
}

struct NativeMediaPlayer: NSViewRepresentable {
    let player: AVPlayer
    let video: Bool

    final class Coordinator: NSObject, AVPlayerViewPictureInPictureDelegate {
        func playerViewShouldAutomaticallyDismissAtPicture(inPictureStart playerView: AVPlayerView) -> Bool { false }

        func playerView(_ playerView: AVPlayerView,
                        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completion: @escaping (Bool) -> Void) {
            // The delegate above keeps the original preview in place.
            completion(true)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.pictureInPictureDelegate = context.coordinator
        view.controlsStyle = video ? .floating : .inline
        view.showsFullScreenToggleButton = video
        view.allowsPictureInPicturePlayback = video
        view.allowsVideoFrameAnalysis = false
        view.updatesNowPlayingInfoCenter = true
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {}
}
#else
struct NativeMediaPlayer: UIViewControllerRepresentable {
    let player: AVPlayer
    let video: Bool

    final class Coordinator: NSObject, AVPlayerViewControllerDelegate {
        func playerViewControllerShouldAutomaticallyDismissAtPictureInPictureStart(_ controller: AVPlayerViewController) -> Bool { false }

        func playerViewController(_ controller: AVPlayerViewController,
                                  restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completion: @escaping (Bool) -> Void) {
            // The delegate above keeps the original preview in place.
            completion(true)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.delegate = context.coordinator
        controller.showsPlaybackControls = true
        controller.allowsPictureInPicturePlayback = video
        controller.allowsVideoFrameAnalysis = false
        controller.updatesNowPlayingInfoCenter = true
        controller.player = player
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {}
}
#endif
