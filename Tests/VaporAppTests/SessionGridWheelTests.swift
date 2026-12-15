// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import XCTest
@testable import VaporApp
@testable import VaporUI

@MainActor
final class SessionGridWheelTests: XCTestCase {
    private final class FixtureWindow: NSWindow {
        var input: NSEvent?
        override var currentEvent: NSEvent? { input ?? super.currentEvent }
        override var occlusionState: NSWindow.OcclusionState { [.visible] }
    }

    private final class Card: NSView {
        var probes = 0
        override func hitTest(_ point: NSPoint) -> NSView? {
            probes += 1
            return super.hitTest(point)
        }
    }

    private final class WheelRecorder: VaporOverlayScrollView {
        var inputs: [NSEvent] = []
        override func scrollWheel(with event: NSEvent) { inputs.append(event) }
    }

    private func event(y: Int32, phase: CGScrollPhase? = nil, momentum: CGMomentumScrollPhase = .none) throws -> NSEvent {
        let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                         wheelCount: 2, wheel1: y, wheel2: 0, wheel3: 0))
        wheel.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase?.rawValue ?? 0))
        wheel.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum.rawValue))
        return try XCTUnwrap(NSEvent(cgEvent: wheel))
    }

    private func flick() throws -> [NSEvent] {
        try [
            event(y: -1, phase: .began), event(y: -32, phase: .changed), event(y: 0, phase: .ended),
            event(y: -14, momentum: .begin), event(y: 0, momentum: .end),
            event(y: 1, phase: .began), event(y: 0, phase: .cancelled),
        ]
    }

    // spec[verify session.grid.layout]
    func testFirstFlickAndMomentumReachTheViewportWithoutProbingCards() async throws {
        _ = NSApplication.shared
        for size in [MainWindowMetrics.compactPreviewSize, CGSize(width: 1_378, height: 934)] {
            let now: UInt64 = 1_799_222_400
            let tasks = (0..<60).map { i in
                TaskRecord(id: "fixture-\(i)", prompt: "Build", title: "Session \(i)", provider: .codex,
                           cwd: "/work/app", project: "app", rexSession: "fixture", state: .working,
                           headline: "Reading files", createdAtSecs: now, updatedAtSecs: now - UInt64(i))
            }
            let store = SnapshotRenderer.makeStore(nowSecs: now, tasks: tasks)
            let host = NSHostingView(rootView: SnapshotRenderer.makeMainWindow(store: store))
            host.sizingOptions = []
            let window = FixtureWindow(contentRect: NSRect(origin: .zero, size: size),
                                       styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            for _ in 0..<12 {
                host.layoutSubtreeIfNeeded()
                await Task.yield()
            }
            func list(in parent: NSView) -> NSScrollView? {
                if let scroll = parent as? NSScrollView,
                   (scroll.documentView?.frame.height ?? 0) > scroll.bounds.height + 200 { return scroll }
                for child in parent.subviews {
                    if let found = list(in: child) { return found }
                }
                return nil
            }
            let scroll = try XCTUnwrap(list(in: host))
            let clip = scroll.contentView
            let card = Card(frame: clip.bounds)
            clip.addSubview(card)
            let point = NSPoint(x: clip.frame.midX, y: clip.frame.midY)
            XCTAssertTrue(clip.hitTest(point) === card)
            card.probes = 0
            for input in try flick() {
                window.input = input
                XCTAssertTrue(clip.hitTest(point) === clip)
            }
            XCTAssertEqual(card.probes, 0)
            XCTAssertNil(clip.hitTest(NSPoint(x: clip.frame.maxX + 1, y: point.y)))
            window.input = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                                                timestamp: 1, windowNumber: window.windowNumber, context: nil,
                                                eventNumber: 1, clickCount: 1, pressure: 1)
            XCTAssertTrue(clip.hitTest(point) === card)
            card.removeFromSuperview()
        }
    }

    func testOnlyOptedInDocumentsForwardTheOriginalWheelEventsToAppKit() throws {
        _ = NSApplication.shared
        let rect = NSRect(x: 0, y: 0, width: 390, height: 240)
        let window = FixtureWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let scroll = WheelRecorder(frame: rect)
        window.contentView = scroll
        let card = Card(frame: rect)
        scroll.documentView = card
        scroll.layoutSubtreeIfNeeded()
        window.input = try event(y: -1, phase: .began)
        let clip = scroll.contentView
        let point = NSPoint(x: clip.frame.midX, y: clip.frame.midY)
        XCTAssertTrue(clip.hitTest(point) === card)
        XCTAssertGreaterThan(card.probes, 0)

        // Record the events at the scroll view, before AppKit enters a live tracking loop.
        let controller = VaporScrollController(wheelTargetsViewport: true)
        controller.attach(scroll)
        let inputs = try flick()
        for input in inputs {
            window.input = input
            let target = try XCTUnwrap(clip.hitTest(point))
            target.scrollWheel(with: input)
        }
        XCTAssertEqual(scroll.inputs.count, inputs.count)
        for (input, delivered) in zip(inputs, scroll.inputs) {
            XCTAssertTrue(input === delivered)
        }
    }
}
