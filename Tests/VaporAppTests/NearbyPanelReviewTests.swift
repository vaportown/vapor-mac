// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

#if DEBUG
import AppKit
import CryptoKit
import SwiftUI
import XCTest
import VaporMacCore
@testable import VaporApp
@testable import VaporTabLink
@testable import VaporUI

@MainActor
final class NearbyPanelReviewTests: XCTestCase {
    private let subject = FieldSubject(kind: .session, id: "selected", host: "studio", project: "clips")
    private func panel(revision: Int = 5, title: String = "Release files") throws -> ConversationPanel {
        let data = Data("""
        {"host_id":"studio","kind":"session","id":"selected","revision":\(revision),"tabs":[
            {"id":"t1","app":"files","title":"\(title)","target":"local-report","pinned":true},
            {"id":"t2","app":"files","title":"Examples","target":"local-drawing","pinned":true},
            {"id":"t3","app":"notes","title":"Minutes","target":"local-note","pinned":false}
        ],"focus":"t2"}
        """.utf8)
        return try ConversationPanel.read(data, for: subject)
    }

    private func row(_ wrapper: String = "wrapper") -> TaskRecord {
        TaskRecord(id: "selected", prompt: "", title: "", provider: .codex, cwd: "", project: "clips",
                   rexSession: "", sessionId: wrapper, state: .working, headline: "",
                   createdAtSecs: 18, updatedAtSecs: 19, hostId: "studio")
    }

    private func destination(_ current: @escaping @MainActor () -> Bool = { true },
                             apply: @escaping @MainActor (NearbyPanelLayout) -> Bool) -> NearbyPanelReview.Destination {
        NearbyPanelReview.Destination(replacing: 0, current: current, fits: { _ in true }, apply: apply)
    }

    // spec[verify field.agent.tabs+2] spec[verify session.live.revocation]
    func testOneViewerOnlyRenamingTheSourceOrClosingTheMacRequiresAnotherReview() async throws {
        let scope = try XCTUnwrap(SharedChapterScope(row()))
        let key = try NearbyPanelReview.binding(scope, subject: subject, owner: "reader")
        // An earlier app suggestion used the same transport without the tab prefix.
        let identity = try scope.binding(owner: "reader")
        let bytes = try JSONEncoder().encode([identity, Data("studio".utf8), Data("selected".utf8), Data("clips".utf8)])
        let design = Data(SHA256.hash(data: bytes))
        XCTAssertEqual(key, Data(SHA256.hash(data: Data("vapor-session-tabs-v1:".utf8) + design)))
        let another = try NearbyPanelReview.binding(scope, subject: subject, owner: "another")
        XCTAssertNotEqual(design, key)
        XCTAssertNotEqual(another, key)
        XCTAssertThrowsError(try NearbyPanelReview.binding(scope, subject: subject, owner: nil))
        let original = try panel()
        for change in ["none", "renamed", "revision", "withdrawn", "login", "app design"] {
            var live = original
            var reads = 0
            var saved: [String] = []
            let host = try NearbyHistoryHost(binding: key, loopback: true, mode: .tabLayout) { [subject] index in
                XCTAssertNil(index)
                return try await NearbyPanelReview.page(original, subject: subject, current: { true }) {
                    reads += 1
                    return live
                }
            }
            defer { host.close() }
            let deadline = ContinuousClock.now + .seconds(4)
            while host.port == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            let code = try XCTUnwrap(host.code)
            XCTAssertLessThanOrEqual((NearbyPanelReview.prefix + code).utf8.count, 128)
            let wrongKey = change == "login" || change == "app design"
            let viewer = try NearbyHistoryViewer(binding: change == "login" ? another : change == "app design" ? design : key,
                                                 code: code, loopback: XCTUnwrap(host.port), mode: .tabLayout)
            defer { viewer.close() }
            XCTAssertEqual(reads, 0)
            if wrongKey {
                do {
                    _ = try await viewer.update(expand: nil)
                    XCTFail("A different invitation reached the layout")
                } catch {}
                XCTAssertEqual(reads, 0)
                continue
            }
            let data = try await viewer.update(expand: nil)
            XCTAssertEqual(reads, 1)
            XCTAssertNil(host.code)
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("local-"))
            let reader = try NearbyPanelReview.Reader(data, destination: destination { layout in
                saved = layout.tabs.map(\.title)
                return true
            })
            XCTAssertTrue(saved.isEmpty)
            XCTAssertTrue(reader.canAccept)
            if change == "renamed" { live = try panel(title: "Changed") }
            if change == "revision" { live = try panel(revision: 6) }
            if change == "withdrawn" { host.close() }
            reader.accept()
            do {
                let applied = try await reader.update(current: { true }) { try await viewer.update(expand: nil) }
                XCTAssertEqual(change, "none")
                XCTAssertTrue(applied)
                XCTAssertFalse(reader.canAccept)
                XCTAssertEqual(saved, ["Release files", "Examples", "Minutes"])
            } catch {
                XCTAssertNotEqual(change, "none", "\(error)")
                XCTAssertTrue(saved.isEmpty)
            }
            XCTAssertEqual(reads, change == "withdrawn" ? 1 : 2)
        }
    }

    // spec[verify field.agent.tabs+2] spec[verify session.live.revocation]
    func testBothSidesOfEveryReadCheckTheSelectedSessionAndLocalEdits() async throws {
        let original = try panel()
        let data = try NearbyPanelLayout(original, for: subject).encoded()
        func selection(_ generation: UInt64, _ wrapper: String) -> ShareSessionTabs.Selection {
            .init(generation: generation, session: PairedQuestionSession(row(wrapper)), subject: subject, panel: original)
        }
        XCTAssertNotEqual(selection(1, "a"), selection(1, "b"))
        XCTAssertNotEqual(selection(1, "a"), selection(2, "a"))
        for before in [true, false] {
            var active = before
            var read = false
            do {
                _ = try await NearbyPanelReview.page(original, subject: subject, current: { active }) {
                    read = true
                    active = false
                    return original
                }
                XCTFail("A changed selection shared a page")
            } catch {}
            XCTAssertEqual(read, before)
        }
        for loss in ["switched", "edited", "cancelled", "changed", "already edited"] {
            var revision = 0
            var selected = true
            var reads = 0
            let target = destination({ revision == 0 }) { _ in
                XCTFail("Overwrite after \(loss)")
                return false
            }
            let reader = try NearbyPanelReview.Reader(data, destination: target)
            reader.accept()
            if loss == "already edited" { revision += 1 }
            do {
                _ = try await reader.update(current: { selected }) {
                    reads += 1
                    if loss == "switched" { selected = false }
                    if loss == "edited" { revision += 1 }
                    if loss == "cancelled" { reader.close() }
                    return loss == "changed" ? data + Data([0]) : data
                }
                XCTFail("Stale review completed")
            } catch {}
            XCTAssertEqual(reads, loss == "already edited" ? 0 : 1)
        }
    }

    // spec[verify session.live.revocation]
    func testLoginChangeDuringFirstReadOrFinalApprovalDiscardsEveryByte() async throws {
        let data = try NearbyPanelLayout(panel(), for: subject).encoded()
        for replacement in ["different", nil] {
            var token: String? = "original"
            var reads = 0
            @MainActor func page() async throws -> Data {
                try await NearbyPanelReview.verifiedPage("original", token: { token }, current: { true }) {
                    reads += 1
                    token = replacement
                    return data
                }
            }
            do {
                _ = try await page()
                XCTFail("Displayed a page received after a login change")
            } catch is CancellationError {}
            do {
                _ = try await page()
                XCTFail("Opened the old connection on a new login")
            } catch is CancellationError {}
            XCTAssertEqual(reads, 1)

            token = "original"
            let reader = try NearbyPanelReview.Reader(data, destination: destination { _ in
                XCTFail("Installed after a login change")
                return false
            })
            reader.accept()
            do {
                _ = try await reader.update(current: { true }, page: page)
                XCTFail("Approved a changed login")
            } catch is CancellationError {}
            XCTAssertEqual(reads, 2)
        }
    }

    func testAnApprovalDuringABackgroundCheckRequiresItsOwnReadAndAppliesOnce() async throws {
        let data = try NearbyPanelLayout(panel(), for: subject).encoded()
        var count = 0
        let reader = try NearbyPanelReview.Reader(data, destination: destination { _ in count += 1; return true })
        let first = try await reader.update(current: { true }) {
            reader.accept()
            return data
        }
        XCTAssertFalse(first)
        XCTAssertTrue(reader.checking)
        XCTAssertEqual(count, 0)
        let second = try await reader.update(current: { true }) { data }
        XCTAssertTrue(second)
        reader.accept()
        do {
            _ = try await reader.update(current: { true }) { XCTFail("Repeated read"); return data }
            XCTFail("Repeated approval")
        } catch {}
        XCTAssertEqual(count, 1)
    }

    // spec[verify field.agent.visibility+2]
    func testMacComparesBothFileTabsAndCancelsOrApprovesThisLayoutOnly() throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        XCTAssertEqual(NSApplication.shared.activationPolicy(), .prohibited)
        VaporFonts.register()
        let directory = ProcessInfo.processInfo.environment["VLINT_WALK_DIR"].map { URL(fileURLWithPath: $0) }
        let tabs = try NearbyPanelLayout(panel(), for: subject)
        for width in [320, 720] {
            var allowed = 0
            var stopped = 0
            let size = CGSize(width: CGFloat(width), height: 440)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            let root = NSHostingView(rootView: PanelLayoutApproval(tabs: tabs, allow: { allowed += 1 }, cancel: { stopped += 1 })
                .font(VaporFont.reading(12))
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                .padding(12).frame(width: size.width, height: size.height, alignment: .topLeading)
                .background(VaporTheme.panelBg).foregroundStyle(VaporTheme.ink)
                .preferredColorScheme(.dark).environment(\.accessibilityEnabled, true))
            root.sizingOptions = []
            root.frame = NSRect(origin: .zero, size: size)
            root.appearance = NSAppearance(named: .darkAqua)
            root.wantsLayer = true
            window.contentView = root
            defer { window.contentView = nil }
            let allow = try SnapshotRenderer.element(in: root, id: "vapor.panel.layout.allow", text: "Show tab code", enabled: true)
            let stop = try SnapshotRenderer.element(in: root, id: "vapor.panel.layout.stop", text: "Cancel", enabled: true)
            XCTAssertFalse(window.isVisible)
            XCTAssertEqual(allowed + stopped, 0)
            if let directory {
                let url = directory.appendingPathComponent("layout-review-\(width).png")
                try SnapshotRenderer.writePNG(root, to: url, size: size)
            }
            XCTAssertEqual((width == 320 ? stop : allow).accessibilityPerformPress?(), true)
            XCTAssertEqual(allowed, width == 720 ? 1 : 0)
            XCTAssertEqual(stopped, width == 320 ? 1 : 0)
        }
    }
}
#endif
