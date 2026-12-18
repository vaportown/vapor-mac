// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import AppKit
import CryptoKit
import SwiftUI
import VaporMacCore
import XCTest
@testable import VaporApp
@testable import VaporUI

/// Only the Forum snapshot comes through this fixture. A post cannot
/// select a transport, request a URL, or fetch file metadata.
private final class CoveHost: URLProtocol, @unchecked Sendable {
    static let file = "f_g2qcmbzc248wrna0vt0x58xjnn"
    static let alt = "The orange dot marks low tide at noon."
    static let png: Data = {
        let canvas = CGContext(data: nil, width: 640, height: 190, bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        canvas.setFillColor(red: 0.10, green: 0.19, blue: 0.26, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 640, height: 190))
        canvas.setStrokeColor(red: 0.33, green: 0.49, blue: 0.57, alpha: 0.6)
        for y in stride(from: 35, through: 155, by: 30) {
            canvas.move(to: CGPoint(x: 22, y: y))
            canvas.addLine(to: CGPoint(x: 618, y: y))
        }
        canvas.strokePath()
        canvas.move(to: CGPoint(x: 22, y: 155))
        canvas.addCurve(to: CGPoint(x: 320, y: 35), control1: CGPoint(x: 130, y: 155), control2: CGPoint(x: 194, y: 35))
        canvas.addCurve(to: CGPoint(x: 618, y: 155), control1: CGPoint(x: 446, y: 35), control2: CGPoint(x: 510, y: 155))
        canvas.setStrokeColor(red: 0.54, green: 0.86, blue: 0.98, alpha: 1)
        canvas.setLineWidth(5)
        canvas.strokePath()
        canvas.setFillColor(red: 1, green: 0.52, blue: 0.13, alpha: 1)
        canvas.fillEllipse(in: CGRect(x: 309, y: 24, width: 22, height: 22))
        let image = NSBitmapImageRep(cgImage: canvas.makeImage()!)
        return image.representation(using: .png, properties: [:])!
    }()

    static func line(_ data: Data, id: String = file) -> String {
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return """
        {"file":"\(id)","sha256":"\(hash)","mime":"image/png","bytes":\(data.count),"alt":"\(alt)"}
        """
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        do {
            guard let url = request.url, request.httpMethod == "GET" else { throw URLError(.badURL) }
            let data: Data
            switch url.path {
            case "/v1/hosts":
                data = try JSONEncoder().encode([HostSummary(hostId: "studio", name: "Studio", online: true,
                                                            lastSeenSecs: 1, projectCount: 1, activeTasks: 1)])
            case "/v1/forum/snapshot":
                let text = "**Quiet cove** is easiest to reach at low tide.\n\n```vapor-image\n\(Self.line(Self.png))\n```"
                let body = String(decoding: try JSONEncoder().encode(text), as: UTF8.self)
                data = Data("""
                {"threads":[{"id":"walk","project":"harbor","title":"Harbor walk","status":"open",
                    "created_by":"person","created_at_secs":1764999900,"updated_at_secs":1765000000}],
                 "posts":[{"id":"cove","project":"harbor","thread_id":"walk","author":"Trip planner",
                    "body":\(body),"created_at_secs":1765000000}],"tasks":[],"decisions":[],"questions":[]}
                """.utf8)
            default: XCTFail("Unexpected request"); throw URLError(.unsupportedURL)
            }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                                 headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
}

@MainActor
final class MacForumImageJourneyTests: XCTestCase {
    private let row = TaskRecord(id: "tour", prompt: "Plan a route", title: "Harbor walk", provider: .codex,
                                 cwd: "/demo/harbor", project: "harbor", rexSession: "walk", accountId: "viewer",
                                 sessionId: "enrolled", state: .working, headline: "Choosing a path",
                                 createdAtSecs: 1_764_999_910, updatedAtSecs: 1_765_000_000, hostId: "studio")

    private var subject: FieldSubject { FieldSubject(row, mode: .local(.defaultLocal), hosts: []) }

    @MainActor private final class Preview {
        var blocks: [Int?] = []
        var active = true
        var deny = false
        var fault: Int?
        var stale: Int?
        var extra = false
        var data = CoveHost.png
        func access(_ row: TaskRecord) -> MacForumImageAccess {
            MacForumImageAccess(subject: FieldSubject(row, mode: .local(.defaultLocal), hosts: []), record: .session(row),
                                generation: 1, visit: 2, current: { self.active }) { [self] file, index in
                let payload = try file.command(for: row, index: index)
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: Any])
                XCTAssertEqual(body["host"] as? String, "studio")
                XCTAssertEqual(body["task"] as? String, "tour")
                XCTAssertEqual(body["session"] as? String, "enrolled")
                XCTAssertEqual(body["provider"] as? String, "codex")
                XCTAssertEqual(body["created_at_secs"] as? UInt64, row.createdAtSecs)
                XCTAssertEqual(body["mime"] as? String, "image/png")
                XCTAssertEqual(body["index"] as? Int, index)
                blocks.append(index)
                guard body["file"] as? String == CoveHost.file, !deny else { throw CocoaError(.fileReadNoPermission) }
                if blocks.count == stale { active = false }
                if blocks.count == fault { throw CocoaError(.fileReadUnknown) }
                guard let index else { return extra ? Data([1]) : Data() }
                let start = index * NearbyFilePreview.blockSize
                return Data(data.dropFirst(start).prefix(NearbyFilePreview.blockSize))
            }
        }
    }

    private func reject(_ service: Preview, _ reference: ForumImage, blocks: [Int?]) async {
        do {
            _ = try await service.access(row).load(reference) { true }
            XCTFail("Unconfirmed preview")
        } catch {}
        XCTAssertEqual(service.blocks, blocks)
    }

    // spec[verify forum.page.rich] spec[verify markdown.remote.no-fetch]
    func testCheckExactSelectionEveryBlockAndAfterDecode() async throws {
        let image = try XCTUnwrap(ForumImage.read(CoveHost.line(CoveHost.png)))
        let other = try XCTUnwrap(ForumImage.read(CoveHost.line(CoveHost.png, id: "f_g2qcmbzc248wrna0vt0x58xjnp")))
        await reject(Preview(), other, blocks: [nil])
        let changed = Preview()
        changed.data[35] ^= 1
        await reject(changed, image, blocks: [nil, 0])
        let short = Preview()
        short.data.removeLast()
        await reject(short, image, blocks: [nil, 0])
        let swapped = Preview()
        swapped.stale = 2
        await reject(swapped, image, blocks: [nil, 0])
        let denied = Preview()
        denied.fault = 3
        await reject(denied, image, blocks: [nil, 0, nil])
        let extra = Preview()
        extra.extra = true
        await reject(extra, image, blocks: [nil])
        let long = Preview()
        long.data = Data(repeating: 9, count: 2 * NearbyFilePreview.blockSize + 1)
        long.stale = 3
        await reject(long, try XCTUnwrap(ForumImage.read(CoveHost.line(long.data))), blocks: [nil, 0, 1])
        let good = Preview()
        let picture = try await good.access(row).load(image) { true }
        XCTAssertEqual(picture.width, 640)
        XCTAssertEqual(good.blocks, [nil, 0, nil])
    }

    func testSwitchingAwayAndBackNeverRestoresARequest() throws {
        let model = MainWindowModel(defaults: nil)
        let id = row.hostIdentity
        model.select(id)
        for action in 0..<4 {
            let visit = model.forumImageVisit
            XCTAssertTrue(model.showsForumImage(id, visit: visit))
            switch action {
            case 0: model.select("other"); model.select(id)
            case 1: model.showsMissions = true; model.showsMissions = false
            case 2: model.compactLayout = true; model.compactShowsDetail = true
                model.compactShowsDetail = false; model.compactShowsDetail = true
            default: model.pane = .newSession; model.pane = .sessions
            }
            XCTAssertFalse(model.showsForumImage(id, visit: visit))
        }
        let service = Preview()
        let page = FieldForumReading(subject, mode: .local(.defaultLocal))
        page.record = .session(row)
        page.snapshot = ForumSnapshot()
        page.thread = "walk"
        XCTAssertNotNil(page.imagePreview(service.access(row)) { true })
        for action in 0..<4 {
            page.openImage = UUID()
            let version = page.imagePage
            switch action {
            case 0: page.folded = true; page.folded = false
            case 1: page.thread = nil; page.thread = "walk"
            case 2: page.choosingApp = true; page.choosingApp = false
            default: page.snapshot = nil; page.snapshot = ForumSnapshot()
            }
            XCTAssertNotEqual(page.imagePage, version)
            XCTAssertNil(page.openImage)
        }
        page.record = .mission(1)
        XCTAssertNil(page.imagePreview(service.access(row)) { true })
        XCTAssertTrue(service.blocks.isEmpty)
    }

    /// A successful read or a changed button alone can't prove the image is
    /// on screen. Sample the tide curve's distinctive cyan in the 2x snapshot.
    private func checkChart(in url: URL, visible: Bool) throws {
        let frame = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: url)))
        var samples = 0
        for y in stride(from: 0, to: frame.pixelsHigh, by: 6) {
            for x in stride(from: 0, to: frame.pixelsWide, by: 6) {
                guard let color = frame.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                      color.blueComponent > 0.84, color.greenComponent > 0.75,
                      (0.4...0.66).contains(color.redComponent),
                      color.greenComponent - color.redComponent > 0.22 else { continue }
                samples += 1
            }
        }
        XCTAssertEqual(samples > 25, visible, "\(url.lastPathComponent) has \(samples) cyan samples")
    }

    // spec[verify forum.page.rich]
    func testReviewImageRecoverAndLeaveThePost() throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        XCTAssertEqual(NSApplication.shared.activationPolicy(), .prohibited)
        VaporFonts.register()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CoveHost.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = VaporClient(mode: .local(.defaultLocal), session: session, useNativeTransport: false)
        let project = ProjectInfo(name: "harbor", path: row.cwd, activeRexSession: false, hostId: "studio")
        let folder = ProcessInfo.processInfo.environment["VLINT_WALK_DIR"].map { URL(fileURLWithPath: $0) }
        let scratch = temporarySnapshotURL()
        let scope = subject
        let row = self.row
        let source = ConversationPanelSource(host: "studio", generation: 1) { selection, edit in
            XCTAssertEqual(scope, selection)
            XCTAssertNil(edit)
            let data = Data("""
            {"host_id":"studio","kind":"session","id":"tour","revision":1,"focus":"guide",
             "tabs":[{"id":"guide","app":"forum","title":"Forum","target":"walk"}]}
            """.utf8)
            return try ConversationPanel.read(data, for: selection)
        }
        for width in [360, 560] {
            let size = CGSize(width: width, height: 820)
            let service = Preview()
            let coordinator = VaporOverlayCoordinator()
            let store = SnapshotRenderer.makeStore(nowSecs: 1_765_000_000, tasks: [row])
            let model = MainWindowModel(defaults: nil)
            model.select(row.hostIdentity, store: store)
            model.panelSizes.remember(560, for: .height(scope))
            let view = VaporFieldDetail(subject: scope, client: client, projects: [project]) {
                SessionDetailView(task: row, store: store, model: model)
            }
            .recordHeader {
                SessionHeaderView(task: row, store: store, model: model, overlayCoordinator: coordinator)
                    .padding(.horizontal, 12).frame(height: 42)
                VaporHairline(subtle: true)
            }
            .environment(coordinator)
            .environment(\.vaporFieldRecord, .session(row))
            .environment(\.macForumImages, service.access(row))
            .environment(\.conversationPanelSource, source)
            .environment(\.panelSizes, model.panelSizes)
            .environment(\.scenePhase, .active)
            .environment(\.accessibilityEnabled, true)
            .frame(width: size.width, height: size.height)
            .background(VaporTheme.panelBg).preferredColorScheme(.dark)
            .transaction { $0.disablesAnimations = true }
            func url(_ key: String) -> URL { folder?.appendingPathComponent("forum-image-\(width)-\(key).png") ?? scratch }
            try SnapshotRenderer.renderPNG(view: view, to: url("return"), size: size) { host in
                XCTAssertEqual(host.window?.isVisible, false)
                @MainActor func button(_ label: String) throws -> AnyObject {
                    do {
                        return try SnapshotRenderer.element(in: host, text: label, enabled: true, timeout: .seconds(5))
                    } catch {
                        try SnapshotRenderer.writePNG(host, to: url("missing"), size: size)
                        XCTFail("Missing \(label) with \(service.blocks.count) requests at \(width) points")
                        throw error
                    }
                }
                @MainActor func press(_ label: String) throws {
                    XCTAssertEqual(try button(label).accessibilityPerformPress?(), true)
                }
                @MainActor func capture(_ key: String) throws {
                    _ = try SnapshotRenderer.element(in: host, text: CoveHost.alt, inScroll: true)
                    try SnapshotRenderer.rejectChapterText([CoveHost.file, "sha256", "vapor-image"], in: host)
                    try SnapshotRenderer.writePNG(host, to: url(key), size: size)
                    try self.checkChart(in: url(key), visible: key == "open")
                }
                _ = try button("Show image")
                XCTAssertTrue(service.blocks.isEmpty)
                try capture("caption")
                service.deny = true
                try press("Show image")
                _ = try button("Try again")
                XCTAssertEqual(service.blocks, [nil])
                try capture("denied")
                service.deny = false
                try press("Try again")
                _ = try button("Hide image")
                XCTAssertEqual(service.blocks, [nil, nil, 0, nil])
                try capture("open")
                try press("Hide image")
                _ = try button("Show image")
                try capture("hidden")
                try press("Show image")
                _ = try button("Hide image")
                XCTAssertEqual(service.blocks, [nil, nil, 0, nil, nil, 0, nil])
                try press("Collapse Forum")
                _ = try button("Expand Forum")
                try SnapshotRenderer.rejectChapterText([CoveHost.alt], in: host)
                try SnapshotRenderer.writePNG(host, to: url("folded"), size: size)
                try self.checkChart(in: url("folded"), visible: false)
                try press("Expand Forum")
                _ = try button("Show image")
                XCTAssertEqual(service.blocks.count, 7)
                try capture("return")
            }
        }
    }
}
#endif
