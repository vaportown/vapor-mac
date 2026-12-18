// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(iOS)
import AVFoundation
import SwiftUI

/// Playback begins only after a tap. An imported project never creates an
/// asset or takes over the microphone session while the person is browsing.
public struct PhoneMusicPreview: View {
    private let audio: Data
    private let current: @MainActor () -> Bool
    @State private var playback = MediaPreviewPlayback()
    @State private var requested = false
    @State private var playing = false
    @Environment(\.scenePhase) private var phase

    public init(_ audio: Data, current: @escaping @MainActor () -> Bool) {
        self.audio = audio
        self.current = current
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(requested ? "Stop" : "Play WAV") {
                if requested { close() }
                else if current(), phase == .active { requested = true }
            }
            .buttonStyle(VaporActionButtonStyle(variant: .secondary))
            .accessibilityIdentifier("ios.music.play")
            if let message = playback.message {
                Text(message).font(VaporFont.reading(13)).foregroundStyle(VaporTheme.warn)
            } else if requested, let player = playback.player {
                Text(playing ? "Playing audio" : "Waiting to play").font(VaporFont.reading(13))
                    .onReceive(player.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main)) {
                        playing = $0 == .playing
                    }
                    .accessibilityIdentifier("ios.music.playing")
                    .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.didPlayToEndTimeNotification,
                                                                     object: player.currentItem)) { _ in close() }
                    .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification,
                                                                     object: player.currentItem)) { _ in playback.failed() }
            } else if requested {
                Text("Opening audio…").font(VaporFont.reading(13))
            }
        }
        .task(id: requested) {
            guard requested, phase == .active, current() else { return }
            let work = Task.detached(priority: .userInitiated) { [audio] in SelectedMediaSource.openMusic(audio) }
            let source = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, requested, phase == .active, current() else { return }
            guard let source else { playback.failed(); return }
            await playback.prepare(source)
            guard !Task.isCancelled, requested, phase == .active, current(), let player = playback.player else { return }
            playback.startAudio(for: player)
            if playback.player === player { player.play() }
        }
        .onChange(of: phase) { _, next in if next != .active { close() } }
        .onDisappear(perform: close)
    }

    private func close() {
        requested = false
        playing = false
        playback.close()
    }
}
#endif
