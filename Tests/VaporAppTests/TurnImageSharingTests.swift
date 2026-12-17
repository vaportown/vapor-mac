// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import VaporMacCore
import VaporUI
import XCTest
@testable import VaporApp

@MainActor
final class TurnImageSharingTests: XCTestCase {
    private func selection() throws -> NearbyChapterSelection {
        let store = PoolStore(environment: ["VAPOR_MAC_LOG_PATH": "/dev/null"], allowConnections: false,
                              locateRex: { nil })
        let model = MainWindowModel(defaults: nil)
        var row = TaskRecord(id: "fixture-task", prompt: "Plot the timings", title: "", provider: .claude,
            cwd: "", project: "", rexSession: "", sessionId: "fixture-wrapper", state: .working, headline: "",
            createdAtSecs: 1, updatedAtSecs: 3, hostId: "fixture-host")
        row.facets["vapor.native_session"] = .object([
            "provider": .string("claude"), "id": .string("11111111-1111-1111-1111-111111111111")
        ])
        let features = DaemonFeatures(version: nil, features: ["history-chapters-v1", "history-turn-original-v1"],
                                      host: "fixture-host")
        let request = try XCTUnwrap(SessionChapterRequest(task: row, features: features, local: true))
        model.selection = row.hostIdentity
        return NearbyChapterSelection(store: store, model: model, scope: try XCTUnwrap(SharedChapterScope(row)),
                                      request: request, current: { true })
    }

    // spec[verify session.live.revocation] spec[verify session.content.relay-opt-in]
    func testImageAndSummaryReplaceEachOtherBeforeAnyAsyncWork() throws {
        let choice = try selection()
        let first = TurnImageVisit(), second = TurnImageVisit()
        let store = choice.store
        store.isMainWindowOpen = true
        var revoked = 0
        let earlier = choice.replaceAccess { revoked += 1 }
        first.review(store.connectionGeneration)
        XCTAssertTrue(store.chapterAccess === earlier)
        func approve(_ visit: TurnImageVisit) {
            visit.allow { generation, withdraw in
                XCTAssertEqual(generation, store.connectionGeneration)
                return choice.replaceAccess(withdraw: withdraw)
            }
        }
        approve(first)
        let grant = try XCTUnwrap(store.chapterAccess)
        XCTAssertEqual(revoked, 1)
        XCTAssertNotNil(first.attempt)
        second.review(store.connectionGeneration)
        XCTAssertTrue(store.chapterAccess === grant)
        approve(second)
        XCTAssertNil(first.attempt)
        let replacement = try XCTUnwrap(store.chapterAccess)
        XCTAssertFalse(grant === replacement)
        approve(first)
        first.stop()
        XCTAssertTrue(store.chapterAccess === replacement)
        XCTAssertNotNil(second.attempt)
        let summary = choice.replaceAccess { revoked += 1 }
        XCTAssertNil(second.attempt)
        XCTAssertTrue(store.chapterAccess === summary)
        second.review(store.connectionGeneration)
        approve(second)
        XCTAssertEqual(revoked, 2)
        store.isMainWindowOpen = false
        XCTAssertNil(second.attempt)
        store.isMainWindowOpen = true
        second.review(store.connectionGeneration)
        approve(second)
        XCTAssertNotNil(second.attempt)
        store.cloudToken = "another-test-account"
        XCTAssertNil(second.attempt)
        store.isMainWindowOpen = false
    }

    private func chart(width: Int = 252, height: Int = 90, noise: Bool = false) throws -> CGImage {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let canvas = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        if noise {
            var seed: UInt32 = 0x912c5a02
            let pixels = try XCTUnwrap(canvas.data).assumingMemoryBound(to: UInt32.self)
            for index in 0..<(width * height) {
                seed = seed &* 1664525 &+ 1013904223
                pixels[index] = (seed >> 8) | 0xff00_0000
            }
        } else {
            canvas.setFillColor(red: 0.13, green: 0.18, blue: 0.24, alpha: 1)
            canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
            canvas.setFillColor(red: 0.4, green: 0.84, blue: 0.78, alpha: 1)
            for (index, value) in [62, 56, 59, 34, 27, 20, 16].enumerated() {
                canvas.fill(CGRect(x: index * 32 + 19, y: 12, width: 22, height: value))
            }
        }
        return try XCTUnwrap(canvas.makeImage())
    }

    // spec[verify session.attachment.verified] spec[verify summary.media.context]
    func testOnlyDisplayedPixelsFitTheBoundedPreview() async throws {
        let local = NSMutableData()
        let sink = try XCTUnwrap(CGImageDestinationCreateWithData(local, UTType.png.identifier as CFString, 1, nil))
        let marker = "Confidential original path"
        let metadata = [kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGDescription: marker]]
        let original = try chart()
        CGImageDestinationAddImage(sink, original, metadata as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(sink))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(local, nil))
        let info = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
        XCTAssertTrue(String(describing: info).contains(marker))
        let displayed = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let sent = try await TurnImageOffer.encode(displayed)
        let expected = try await TurnImageOffer.encode(original)
        XCTAssertEqual(sent, expected)
        let clean = try XCTUnwrap(CGImageSourceCreateWithData(sent as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(clean, 0, nil) as? [String: Any])
        XCTAssertFalse(String(describing: props).contains(marker))
        XCTAssertEqual(CGImageSourceCreateImageAtIndex(clean, 0, nil)?.width, 252)
        do {
            _ = try await TurnImageOffer.encode(chart(width: 480, height: 480, noise: true))
            XCTFail("Sent an oversized PNG")
        } catch let error as CocoaError { XCTAssertEqual(error.code, .fileReadTooLarge) }
        do {
            _ = try await TurnImageOffer.encode(chart(width: 1601))
            XCTFail("Accepted a preview outside the display bound")
        } catch let error as CocoaError { XCTAssertEqual(error.code, .fileReadCorruptFile) }
    }
}

#if DEBUG
private struct ImageConsentFixture: View {
    let chart: CGImage
    let visit: TurnImageVisit

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Latest turn").font(VaporFont.bold(13))
            Image(decorative: chart, scale: 1)
            TurnImageConsent(phase: visit.phase, turn: 5,
                summary: "Median launch time fell from 62 ms to 16 ms over seven builds.",
                review: { visit.review(7) },
                allow: { visit.allow { _, _ in throw CocoaError(.fileReadNoPermission) } },
                stop: { visit.stop() })
        }
        .foregroundStyle(VaporTheme.ink).padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(VaporTheme.panelBg)
    }
}

extension TurnImageSharingTests {
    // spec[verify summary.media.context] spec[verify session.content.relay-opt-in]
    func testReviewCancelAndRecoverOnNarrowAndWideMac() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let output = ProcessInfo.processInfo.environment["VLINT_WALK_DIR"].map { URL(fileURLWithPath: $0) } ?? scratch
        for width in [320, 480] {
            let visit = TurnImageVisit()
            let view = ImageConsentFixture(chart: try chart(), visit: visit)
                .environment(\.accessibilityEnabled, true)
            let size = CGSize(width: width, height: 500)
            try SnapshotRenderer.renderPNG(view: view, to: scratch.appendingPathComponent("end.png"), size: size) { host in
                @MainActor func button(_ id: String) throws -> AnyObject {
                    try SnapshotRenderer.element(in: host, id: "vapor.turnImage." + id, enabled: true)
                }
                @MainActor func press(_ id: String) throws {
                    XCTAssertEqual(try button(id).accessibilityPerformPress?(), true)
                }
                @MainActor func save(_ name: String) throws {
                    let path = output.appendingPathComponent("turn-image-\(name)-\(width).png")
                    host.displayIfNeeded()
                    try SnapshotRenderer.writePNG(host, to: path, size: size)
                }
                try save("preview")
                _ = try button("review")
                try press("review")
                _ = try button("allow")
                _ = try button("cancel")
                XCTAssertNil(visit.attempt)
                try save("review")
                try press("cancel")
                _ = try button("review")
                XCTAssertNil(visit.attempt)
                try press("review")
                try press("allow")
                _ = try button("review")
                guard case .unavailable = visit.phase else { return XCTFail("Stale approval survived") }
                XCTAssertNil(visit.attempt)
                try save("withdrawn")
                try press("review")
                try press("cancel")
                _ = try button("review")
                guard case .idle = visit.phase else { return XCTFail("Could not dismiss the retry") }
            }
        }
    }
}
#endif
