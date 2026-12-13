// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
@testable import VaporML
import XCTest

@MainActor
final class MediaAudioSessionTests: XCTestCase {
    func testCaptureWinsAgainstAPlayingPreviewAndAnyPendingPreview() throws {
        let audio = MediaAudioSession()
        let first = NSObject()
        let second = NSObject()
        var stops = 0
        let preview = try audio.beginPreview(video: true) { stops += 1 }
        try audio.activatePreview(preview)
        try audio.beginRecording(first)
        XCTAssertEqual(stops, 1)
        XCTAssertThrowsError(try audio.activatePreview(preview))
        XCTAssertThrowsError(try audio.beginRecording(second))
        audio.endRecording(second)
        audio.endPreview(preview)
        XCTAssertThrowsError(try audio.beginPreview(video: false, stop: {}))
        audio.endRecording(first)
        let next = try audio.beginPreview(video: false, stop: {})
        audio.endPreview(preview)
        XCTAssertNoThrow(try audio.activatePreview(next))
        XCTAssertEqual(stops, 1)
    }

    func testCloseIsIdempotentAndReleasesOnlyItsPreview() throws {
        let audio = MediaAudioSession()
        let first = try audio.beginPreview(video: false) { XCTFail("The sheet was closed") }
        XCTAssertThrowsError(try audio.beginPreview(video: true, stop: {}))
        audio.endPreview(first)
        audio.endPreview(first)
        XCTAssertThrowsError(try audio.activatePreview(first))
        let second = try audio.beginPreview(video: true) { XCTFail("No recording requested") }
        audio.endPreview(first)
        XCTAssertNoThrow(try audio.activatePreview(second))
        audio.endPreview(second)
        XCTAssertNoThrow(try audio.beginRecording(NSObject()))
    }
}
