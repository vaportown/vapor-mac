// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import AVFoundation
import Foundation
import XCTest
@testable import VaporApp
@testable import VaporUI

@MainActor
final class SelectedMediaTests: XCTestCase {
    private func selection(_ url: URL) throws -> SelectedMediaSource {
        let attachment = try XCTUnwrap(ComposerAttachmentStore.importFileURLs([url]).first)
        guard case .media(let source) = SelectedAttachmentPreview.read(attachment) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return source
    }

    /// Eight seconds of silent 8 kHz, 16-bit mono PCM in a standard WAV header.
    private func wave() -> Data {
        let samples = Data(count: 8 * 8_000 * 2)
        func le<T: FixedWidthInteger>(_ number: T) -> Data { withUnsafeBytes(of: number.littleEndian) { Data($0) } }
        var file = Data("RIFF".utf8)
        file += le(UInt32(samples.count + 36))
        file += Data("WAVEfmt ".utf8)
        file += le(UInt32(16)) + le(UInt16(1)) + le(UInt16(1))
        file += le(UInt32(8_000)) + le(UInt32(16_000)) + le(UInt16(2)) + le(UInt16(16))
        file += Data("data".utf8) + le(UInt32(samples.count)) + samples
        return file
    }

    func testNativeAudioReaderCanSeekWithinSelectedWAVAndRejectsReplacement() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("Silence.wav")
        let file = wave()
        try file.write(to: url)
        let source = try selection(url)
        let playable = try await source.asset.load(.isPlayable)
        let duration = try await source.asset.load(.duration)
        XCTAssertTrue(playable)
        XCTAssertEqual(duration.seconds, 8, accuracy: 0.01)
        XCTAssertEqual(source.asset.referenceRestrictions, .forbidAll)
        XCTAssertEqual(try source.read(offset: 0, upTo: Int.max), file.prefix(64 * 1024))
        XCTAssertEqual(try source.read(offset: Int64(file.count - 6), upTo: 12), file.suffix(6))
        XCTAssertThrowsError(try source.read(offset: -1, upTo: 1))
        try Data("different media".utf8).write(to: url, options: .atomic)
        XCTAssertThrowsError(try source.read(offset: 0, upTo: 16))
    }

    func testNativeReaderRecognizesTheSelfContainedVideoAndLeavesPlaybackPaused() async throws {
        // Two 32x32 solid violet frames generated with ffmpeg's color source.
        let url = try XCTUnwrap(Bundle.module.url(forResource: "violet", withExtension: "mp4", subdirectory: "MediaFixtures"))
        let source = try selection(url)
        let playable = try await source.asset.load(.isPlayable)
        let tracks = try await source.asset.loadTracks(withMediaType: .video)
        XCTAssertTrue(playable)
        XCTAssertEqual(tracks.count, 1)
        let frame = try await AVAssetImageGenerator(asset: source.asset).image(at: .zero)
        let bitmap = NSBitmapImageRep(cgImage: frame.image)
        let pixel = try XCTUnwrap(bitmap.colorAt(x: 10, y: 10)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(pixel.redComponent, 0.35)
        XCTAssertGreaterThan(pixel.blueComponent, 0.35)
        XCTAssertLessThan(pixel.greenComponent, 0.2)
        let player = AVPlayer(playerItem: .init(asset: source.asset))
        XCTAssertEqual(player.timeControlStatus, .paused)
    }

    func testAnExternalPlaylistNamedAsVideoCannotRequestItsContents() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("#EXTM3U\nhttps://example.invalid/segment\n".utf8).write(to: url)
        XCTAssertThrowsError(try selection(url))
    }
}
