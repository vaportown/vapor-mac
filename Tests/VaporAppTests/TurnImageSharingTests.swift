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
        let first = TurnVisit(), second = TurnVisit()
        let store = choice.store
        store.isMainWindowOpen = true
        var revoked = 0
        let earlier = choice.replaceAccess { revoked += 1 }
        first.review(store.connectionGeneration)
        XCTAssertTrue(store.chapterAccess === earlier)
        func approve(_ visit: TurnVisit) {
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

    // spec[verify session.content.relay-opt-in] spec[verify session.attachment.verified]
    func testOversizeNeedsAnotherReviewAndALateResizeCannotReplaceANewChoice() async throws {
        let data = NSMutableData()
        let sink = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(sink, try chart(width: 480, height: 480, noise: true), nil)
        XCTAssertTrue(CGImageDestinationFinalize(sink))
        let original = try XCTUnwrap(TurnImage(.image(data as Data)))
        let choice = try selection()
        let visit = TurnVisit()
        var withdrawn = 0
        func allow() throws -> UUID {
            visit.allow { generation, stop in
                XCTAssertEqual(generation, 7)
                return SharedChapterAccess(scope: choice.scope) { withdrawn += 1; stop() }
            }
            return try XCTUnwrap(visit.attempt)
        }
        visit.review(7)
        let first = try allow()
        let rejected = try await visit.approvedPNG(original, for: first, validate: {})
        XCTAssertNil(rejected)
        XCTAssertNil(visit.attempt)
        XCTAssertEqual(withdrawn, 1)
        guard case .review = visit.phase else { return XCTFail("Expected a fresh review.") }
        let smaller = try XCTUnwrap(visit.smaller)
        XCTAssertTrue(smaller.matches(original))
        XCTAssertLessThan(smaller.image.width, original.image.width)
        let second = try allow()
        XCTAssertNotEqual(first, second)
        let approved = try await visit.approvedPNG(smaller, for: second, validate: {})
        let bytes = try XCTUnwrap(approved)
        XCTAssertLessThanOrEqual(bytes.count, NearbyFilePreview.blockSize)
        let delivered = try await smaller.checkedPNG(.image(data as Data))
        XCTAssertEqual(delivered, bytes)
        visit.stop()
        XCTAssertNil(visit.smaller)
        XCTAssertEqual(withdrawn, 2)
        visit.review(7)
        let old = try allow()
        do {
            _ = try await visit.approvedPNG(original, for: old) { visit.review(8) }
            XCTFail("The previous image took over a newer review.")
        } catch is CancellationError {}
        XCTAssertNil(visit.smaller)
        XCTAssertNil(visit.attempt)
        XCTAssertEqual(withdrawn, 3)
    }

    // spec[verify session.attachment.verified] spec[verify summary.media.context]
    func testImageReviewUsesOnlyOneFrameAndRejectsAnEditedSource() async throws {
        for type in [UTType.png, .jpeg, .gif] {
            let data = NSMutableData()
            let frames = type == .gif ? 2 : 1
            let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, type.identifier as CFString, frames, nil))
            CGImageDestinationAddImage(destination, try chart(), nil)
            if frames > 1 { CGImageDestinationAddImage(destination, try chart(noise: true), nil) }
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            let input = data as Data
            let reviewed = try XCTUnwrap(TurnImage(.image(input)))
            XCTAssertEqual(reviewed.part, frames > 1 ? .firstFrame : nil)
            let clean = try await reviewed.checkedPNG(.image(input))
            let output = try XCTUnwrap(CGImageSourceCreateWithData(clean as CFData, nil))
            XCTAssertEqual(CGImageSourceGetType(output) as String?, UTType.png.identifier)
            XCTAssertEqual(CGImageSourceGetCount(output), 1)
            XCTAssertEqual(CGImageSourceCreateImageAtIndex(output, 0, nil)?.width, 252)
            if frames > 1 {
                XCTAssertNil(NearbyFileDisplay.firstFrame(input, types: [UTType.gif.identifier], allowAnimation: false))
            }
            do {
                _ = try await reviewed.checkedPNG(.image(input + Data("hidden edit".utf8)))
                XCTFail("The same rendered pixels must not conceal a changed original.")
            } catch let error as CocoaError { XCTAssertEqual(error.code, .fileReadNoPermission) }
        }
        XCTAssertNil(TurnImage(.diagramSource("graph LR; A --> B")))
        XCTAssertNil(TurnImage(.media(Data([1, 2]), mime: "audio/mp4")))
        XCTAssertNil(TurnImage(.media(Data([1, 2]), mime: "video/mp4")))
        XCTAssertNil(TurnImage(.image(Data("<svg />".utf8))))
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
        let sent = try await TurnOffer.encode(displayed)
        let expected = try await TurnOffer.encode(original)
        XCTAssertEqual(sent, expected)
        let clean = try XCTUnwrap(CGImageSourceCreateWithData(sent as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(clean, 0, nil) as? [String: Any])
        XCTAssertFalse(String(describing: props).contains(marker))
        XCTAssertEqual(CGImageSourceCreateImageAtIndex(clean, 0, nil)?.width, 252)
        do {
            _ = try await TurnOffer.encode(chart(width: 480, height: 480, noise: true))
            XCTFail("Sent an oversized PNG")
        } catch let error as CocoaError { XCTAssertEqual(error.code, .fileReadTooLarge) }
        do {
            _ = try await TurnOffer.encode(chart(width: 1601))
            XCTFail("Accepted a preview outside the display bound")
        } catch let error as CocoaError { XCTAssertEqual(error.code, .fileReadCorruptFile) }
    }
}

#if DEBUG
private struct TurnConsentFixture: View {
    let chart: CGImage
    let visit: TurnVisit
    let original: String?
    var part: NearbyTurn.ImagePart?
    var smaller: CGImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Latest turn").font(VaporFont.bold(13))
            if let original { VaporMarkdown(original) }
            else { Image(decorative: chart, scale: 1) }
            TurnConsent(phase: visit.phase, turn: 5,
                summary: "Median launch time fell from 62 ms to 16 ms over seven builds.",
                original: original, part: part, smaller: smaller,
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
        try reviewCancelAndRecover(original: nil)
        let cases: [(NearbyTurn.ImagePart?, String)] = [(.firstPage, "page"), (.firstFrame, "frame"), (nil, "smaller")]
        for (part, name) in cases {
            let visit = TurnVisit()
            let compact = name == "smaller" ? try chart() : nil
            let view = TurnConsentFixture(chart: try chart(), visit: visit, original: nil, part: part, smaller: compact)
                .environment(\.accessibilityEnabled, true)
            let folder = ProcessInfo.processInfo.environment["VLINT_WALK_DIR"].map { URL(fileURLWithPath: $0) }
            let path = folder?.appendingPathComponent("turn-image-\(name)-320.png") ??
                FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
            defer { if folder == nil { try? FileManager.default.removeItem(at: path) } }
            try SnapshotRenderer.renderPNG(view: view, to: path, size: CGSize(width: 320, height: compact == nil ? 540 : 640)) { host in
                let review = try SnapshotRenderer.element(in: host, id: "vapor.turnImage.review", enabled: true)
                XCTAssertEqual(review.accessibilityPerformPress?(), true)
                if compact != nil { _ = try SnapshotRenderer.element(in: host, id: "vapor.turnImage.smaller") }
                _ = try SnapshotRenderer.element(in: host, id: "vapor.turnImage.allow", enabled: true)
                _ = try SnapshotRenderer.element(in: host, id: "vapor.turnImage.cancel", enabled: true)
                XCTAssertNil(visit.attempt)
            }
        }
    }

    // spec[verify session.content.relay-opt-in] spec[verify session.live.revocation]
    func testReviewLiteralReplyAndCancelBeforeAllowingOnMac() throws {
        try reviewCancelAndRecover(original: "Read [results](https://example.test/private) for all seven builds.")
    }

    // spec[verify session.content.relay-opt-in]
    func testLongLiteralSourceScrollsWithoutPushingTheReviewControlsOutOfReach() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let reply = String(repeating: "Review the full [report](https://example.test/long).\n", count: 60)
        let view = TurnConsent(phase: .review, turn: 5, summary: "The report is ready.", original: reply,
                               review: {}, allow: {}, stop: {})
            .padding(18)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(VaporTheme.panelBg)
            .environment(\.accessibilityEnabled, true)
        let folder = ProcessInfo.processInfo.environment["VLINT_WALK_DIR"].map { URL(fileURLWithPath: $0) }
        let output = folder?.appendingPathComponent("turn-reply-long-320.png") ??
            FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { if folder == nil { try? FileManager.default.removeItem(at: output) } }
        try SnapshotRenderer.renderPNG(view: view, to: output, size: CGSize(width: 320, height: 540)) { host in
            _ = try SnapshotRenderer.element(in: host, id: "vapor.turnReply.allow", enabled: true)
            _ = try SnapshotRenderer.element(in: host, id: "vapor.turnReply.cancel", enabled: true)
            @MainActor func scrollable(_ view: NSView) -> Bool {
                if let scroll = view as? NSScrollView, let document = scroll.documentView,
                   scroll.contentView.bounds.height > 0, document.frame.height > scroll.contentView.bounds.height { return true }
                return view.subviews.contains { scrollable($0) }
            }
            XCTAssertTrue(scrollable(host))
        }
    }

    private func reviewCancelAndRecover(original: String?) throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let output = ProcessInfo.processInfo.environment["VLINT_WALK_DIR"].map { URL(fileURLWithPath: $0) } ?? scratch
        for width in [320, 480] {
            let visit = TurnVisit()
            let view = TurnConsentFixture(chart: try chart(), visit: visit, original: original)
                .environment(\.accessibilityEnabled, true)
            let size = CGSize(width: width, height: original == nil ? 500 : 620)
            let controls = original == nil ? "vapor.turnImage." : "vapor.turnReply."
            let prefix = original == nil ? "turn-image" : "turn-reply"
            try SnapshotRenderer.renderPNG(view: view, to: scratch.appendingPathComponent("end.png"), size: size) { host in
                @MainActor func button(_ id: String) throws -> AnyObject {
                    try SnapshotRenderer.element(in: host, id: controls + id, enabled: true)
                }
                @MainActor func press(_ id: String) throws {
                    XCTAssertEqual(try button(id).accessibilityPerformPress?(), true)
                }
                @MainActor func save(_ name: String) throws {
                    let path = output.appendingPathComponent("\(prefix)-\(name)-\(width).png")
                    host.displayIfNeeded()
                    try SnapshotRenderer.writePNG(host, to: path, size: size)
                }
                try save("preview")
                _ = try button("review")
                try press("review")
                _ = try button("allow")
                _ = try button("cancel")
                if let original {
                    _ = try SnapshotRenderer.element(in: host, id: "vapor.turnReply.source", text: original)
                }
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
