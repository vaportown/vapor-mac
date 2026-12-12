// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AVKit
import SwiftUI
@testable import VaporML
@testable import VaporUI
import XCTest

@MainActor
final class MediaPlaybackTests: XCTestCase {
    private func video() throws -> URL {
        try XCTUnwrap(Bundle.module.url(forResource: "violet", withExtension: "mp4", subdirectory: "MediaFixtures"))
    }

    func testPreviewStartsPausedWithNativeControlsAndStopsBeforeRecording() async throws {
        let source = try XCTUnwrap(SelectedMediaSource.openSelection(video()))
        let audio = MediaAudioSession()
        let playback = MediaPreviewPlayback(audio: audio)
        await playback.prepare(source)
        let player = try XCTUnwrap(playback.player)
        XCTAssertTrue(playback.video)
        XCTAssertEqual(player.timeControlStatus, .paused)
        XCTAssertEqual(player.audiovisualBackgroundPlaybackPolicy, .continuesIfPossible)
        XCTAssertFalse(player.allowsExternalPlayback)
        XCTAssertEqual(player.currentItem?.asset.referenceRestrictions, .forbidAll)
        let host = NSHostingView(rootView: MediaPreviewView(playback: playback))
        host.frame = .init(x: 0, y: 0, width: 440, height: 300)
        host.layoutSubtreeIfNeeded()
        let view = try XCTUnwrap(nativePlayer(in: host))
        XCTAssertTrue(view.player === player)
        XCTAssertTrue(view.showsFullScreenToggleButton)
        XCTAssertTrue(view.allowsPictureInPicturePlayback)
        XCTAssertTrue(view.updatesNowPlayingInfoCenter)
        XCTAssertFalse(view.allowsVideoFrameAnalysis)
        let recorder = NSObject()
        try audio.beginRecording(recorder)
        XCTAssertNil(player.currentItem)
        XCTAssertNil(playback.player)
        XCTAssertNotNil(playback.message)
        playback.startAudio(for: player)
        XCTAssertThrowsError(try audio.beginPreview(video: false, stop: {}))
        audio.endRecording(recorder)
        playback.close()
    }

    func testAudioOnlyPreviewUsesInlineControlsAndReleasesTheSessionWhenRemoved() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let silence = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
            silence.frameLength = silence.frameCapacity
            silence.floatChannelData?[0].update(repeating: 0, count: Int(silence.frameLength))
            try file.write(from: silence)
        }
        let source = try XCTUnwrap(SelectedMediaSource.openSelection(url))
        let audio = MediaAudioSession()
        var playback: MediaPreviewPlayback? = MediaPreviewPlayback(audio: audio)
        await playback?.prepare(source)
        let player = try XCTUnwrap(playback?.player)
        XCTAssertEqual(playback?.video, false)
        XCTAssertEqual(player.timeControlStatus, .paused)
        let host = NSHostingView(rootView: NativeMediaPlayer(player: player, video: false))
        host.frame = .init(x: 0, y: 0, width: 440, height: 150)
        host.layoutSubtreeIfNeeded()
        let view = try XCTUnwrap(nativePlayer(in: host))
        XCTAssertEqual(view.controlsStyle, .inline)
        XCTAssertFalse(view.showsFullScreenToggleButton)
        XCTAssertFalse(view.allowsPictureInPicturePlayback)
        XCTAssertTrue(view.updatesNowPlayingInfoCenter)
        playback = nil
        XCTAssertNil(player.currentItem)
        XCTAssertNoThrow(try audio.beginPreview(video: false, stop: {}))
    }

    func testAFileThatFinishesPreparingDuringRecordingDoesNotTakeTheSession() async throws {
        let source = try XCTUnwrap(SelectedMediaSource.openSelection(video()))
        let audio = MediaAudioSession()
        let recording = NSObject()
        try audio.beginRecording(recording)
        let playback = MediaPreviewPlayback(audio: audio)
        await playback.prepare(source)
        XCTAssertNil(playback.player)
        XCTAssertNotNil(playback.message)
        playback.close()
        XCTAssertThrowsError(try audio.beginPreview(video: true, stop: {}))
        audio.endRecording(recording)
        XCTAssertNoThrow(try audio.beginPreview(video: true, stop: {}))
    }

    private func nativePlayer(in view: NSView) -> AVPlayerView? {
        if let player = view as? AVPlayerView { return player }
        for subview in view.subviews {
            if let player = nativePlayer(in: subview) { return player }
        }
        return nil
    }

    func testFilesPreviewUsesOnlyTheSelectedSnapshotUntilClose() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        try FileManager.default.copyItem(at: video(), to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let original = try Data(contentsOf: url)
        let source = try XCTUnwrap(SelectedMediaSource.openSelection(url))
        let unrelated = Data("replacement".utf8)
        try unrelated.write(to: url, options: .atomic)
        XCTAssertEqual(try source.read(offset: 0, upTo: original.count), original)
        XCTAssertFalse(source.asset.url.absoluteString.contains(url.lastPathComponent))
        let playback = MediaPreviewPlayback(audio: MediaAudioSession())
        await playback.prepare(source)
        let player = try XCTUnwrap(playback.player)
        playback.close()
        XCTAssertNil(player.currentItem)
        XCTAssertNil(playback.player)
        XCTAssertEqual(try Data(contentsOf: url), unrelated)
    }

    func testFilesPreviewRejectsLinksAndDisguisedPlaylists() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: video())
        XCTAssertNil(SelectedMediaSource.openSelection(url))
        try FileManager.default.removeItem(at: url)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("#EXTM3U\nhttps://example.invalid/segment\n".utf8).write(to: url)
        XCTAssertNil(SelectedMediaSource.openSelection(url))
        XCTAssertNil(SelectedMediaSource.openSelection(try XCTUnwrap(URL(string: "https://example.invalid/file.mp4"))))
    }
}
