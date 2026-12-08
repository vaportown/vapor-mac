import AppKit
import QuartzCore
import SwiftUI
import VaporMacCore
import XCTest
@testable import VaporApp

@MainActor
final class DisplayScrollTests: XCTestCase {
    func testVisibleSessionListOnHighRefreshDisplay() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["VAPOR_SCROLL_RECEIPT"] else { throw XCTSkip("Opt-in visible display measurement") }
        let lease = try JSONSerialization.jsonObject(with: Data((environment["LOCAL_EFFICIENCY_LEASE"] ?? "{}").utf8)) as? [String: Any]
        let output = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard lease?["lane"] as? String == "mac-ui" else { XCTFail("Use the scheduled mac-ui lane"); return }
        let app = NSApplication.shared
        let originalPolicy = app.activationPolicy()
        _ = app.setActivationPolicy(.regular)
        app.finishLaunching()
        defer { _ = app.setActivationPolicy(originalPolicy) }
        // Command-line XCTest drives a CF run loop. Deliver AppKit's window-server
        // events just as NSApplication.run does in the shipping app.
        func deliverAppEvents() {
            while let event = app.nextEvent(matching: .any, until: Date(), inMode: .default, dequeue: true) {
                app.sendEvent(event)
            }
            app.updateWindows()
        }
        let display = NSScreen.screens.max { $0.maximumFramesPerSecond < $1.maximumFramesPerSecond }
        guard let display, display.maximumFramesPerSecond >= 120 else {
            let receipt: [String: Any] = ["eligible": false, "maximumDisplayHz": display?.maximumFramesPerSecond ?? 0]
            try JSONSerialization.data(withJSONObject: receipt, options: [.prettyPrinted, .sortedKeys]).write(to: output)
            throw XCTSkip("The scheduled display does not advertise 120 Hz")
        }

        let now: UInt64 = 1_765_000_600
        let tasks = (0..<100).map { index in
            TaskRecord(id: "fixture-\(index)", prompt: "Build the fixture project", title: "Verify session \(index)",
                       provider: index.isMultiple(of: 2) ? .codex : .claude, cwd: "/tmp/vapor-fixture", project: "vapor", rexSession: "fixture",
                       state: .working, headline: "Compiling the selected workspace", createdAtSecs: now - 1200, updatedAtSecs: now - UInt64(index))
        }
        let store = SnapshotRenderer.makeStore(nowSecs: now, page: .pool, tasks: tasks)
        let host = NSHostingView(rootView: SnapshotRenderer.makeMainWindow(store: store))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 390, height: 780),
                              styleMask: [.titled], backing: .buffered, defer: false, screen: display)
        window.isReleasedWhenClosed = false
        window.title = "Vapor scroll measurement"
        defer { window.close() }
        window.contentView = host
        window.setFrameOrigin(CGPoint(x: display.visibleFrame.midX - 195, y: display.visibleFrame.midY - 390))
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.level = .floating
        app.activate()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        let visibilityDeadline = ContinuousClock.now + .seconds(3)
        while !window.occlusionState.contains(.visible), ContinuousClock.now < visibilityDeadline {
            deliverAppEvents()
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(window.occlusionState.contains(.visible), "The scheduled test window must be onscreen before measurement")

        func scrollViews(in view: NSView) -> [NSScrollView] {
            ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews)
        }
        let scroll = try XCTUnwrap(scrollViews(in: host).max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) })
        XCTAssertTrue(scroll.contentView.wantsLayer)
        let probe = ScrollDisplayProbe(scroll: scroll)
        let link = host.displayLink(target: probe, selector: #selector(ScrollDisplayProbe.tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 120, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        defer { link.invalidate() }
        let start = ContinuousClock.now
        while probe.intervals.count < 240, ContinuousClock.now - start < .seconds(8) {
            deliverAppEvents()
            try await Task.sleep(for: .milliseconds(25))
        }
        link.invalidate()
        let intervals = probe.intervals.sorted()
        let receipt: [String: Any] = [
            "eligible": true, "maximumDisplayHz": display.maximumFramesPerSecond, "callbackIntervals": intervals.count,
            "medianCallbackMs": intervals.isEmpty ? 0 : intervals[intervals.count / 2],
            "p95CallbackMs": intervals.isEmpty ? 0 : intervals[Int(Double(intervals.count - 1) * 0.95)],
            "measuredIntervalsMs": probe.intervals, "intervalsOver12_5ms": intervals.filter { $0 > 12.5 }.count,
            "scrollPointsTraversed": probe.distance, "visibleThroughout": probe.visible, "rows": tasks.count,
        ]
        try JSONSerialization.data(withJSONObject: receipt, options: [.prettyPrinted, .sortedKeys]).write(to: output)
        XCTAssertGreaterThanOrEqual(intervals.count, 220)
        XCTAssertTrue(probe.visible)
        XCTAssertGreaterThan(probe.distance, 1000)
    }
}

@MainActor
private final class ScrollDisplayProbe: NSObject {
    let scroll: NSScrollView
    var intervals: [Double] = []
    var distance: CGFloat = 0
    var visible = true
    private var last: CFTimeInterval?
    private var frames = 0

    init(scroll: NSScrollView) { self.scroll = scroll }

    @objc func tick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        if frames > 12, let last { intervals.append((now - last) * 1_000) }
        last = now
        frames += 1
        let clip = scroll.contentView
        let old = clip.bounds.origin.y
        let maxY = max(0, (scroll.documentView?.frame.height ?? 0) - clip.bounds.height)
        let destination = min(maxY, CGFloat(frames) * 8)
        clip.scroll(to: CGPoint(x: 0, y: destination))
        scroll.reflectScrolledClipView(clip)
        distance += abs(clip.bounds.origin.y - old)
        visible = visible && scroll.window?.occlusionState.contains(.visible) == true
    }
}
