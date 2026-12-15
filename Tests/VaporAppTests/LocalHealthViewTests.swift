// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporUI
import XCTest
@testable import VaporApp

@MainActor
final class LocalHealthViewTests: XCTestCase {
    private struct Settings: View {
        let load: LocalHealthReader.Load
        @State private var expanded = false
        var body: some View {
            VaporAdvancedSettings("Diagnostics", expanded: $expanded) {
                LocalHealthSection(load: load)
            }
            .environment(\.accessibilityEnabled, true)
        }
    }

    private let status = ["health", "--json"]
    private let start = ["health", "development", "on"]
    private let stop = ["health", "development", "off"]

    private func element(_ item: NSObject, _ id: String, depth: Int = 0) -> AnyObject? {
        guard depth < 24 else { return nil }
        if (item as AnyObject).accessibilityIdentifier?() == id { return item }
        let selector = NSSelectorFromString("accessibilityChildren")
        guard item.responds(to: selector),
              let children = item.perform(selector)?.takeUnretainedValue() as? NSArray else { return nil }
        for case let child as NSObject in children {
            if let found = element(child, id, depth: depth + 1) { return found }
        }
        return nil
    }

    private func settings(width: CGFloat, load: @escaping LocalHealthReader.Load) -> NSWindow {
        _ = NSApplication.shared
        let frame = NSRect(x: 0, y: 0, width: width, height: 500)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: Settings(load: load).frame(width: width))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return window
    }

    private func find(_ action: String, in host: NSView) async throws -> AnyObject {
        let id = action == "advanced" ? "vapor.settings.advanced" : "vapor.health." + action
        let deadline = ContinuousClock.now + .seconds(3)
        while element(host, id) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
            host.layoutSubtreeIfNeeded()
        }
        return try XCTUnwrap(element(host, id), id)
    }

    private func press(_ action: String, in host: NSView) async throws {
        let button = try await find(action, in: host)
        XCTAssertEqual(button.accessibilityPerformPress?(), true, action)
        await Task.yield()
        host.layoutSubtreeIfNeeded()
    }

    // spec[verify health.development.local]
    func testSettingsReadsOnlyInAdvancedAndAsksBeforeErasing() async throws {
        let off = try DisabledHealthHistory.empty.report()
        for width in [CGFloat(286), 604] {
            var enabled = false
            var calls = [[String]]()
            let window = settings(width: width) { args in
                calls.append(args)
                if args == self.status { return enabled ? LocalHealthExample.data : off }
                XCTAssertEqual(args, enabled ? self.stop : self.start)
                enabled.toggle()
                return Data()
            }
            defer { window.close() }
            let host = try XCTUnwrap(window.contentView)
            XCTAssertTrue(calls.isEmpty)
            try await press("advanced", in: host)
            _ = try await find("enable", in: host)
            XCTAssertEqual(calls, [status])
            try await press("enable", in: host)
            _ = try await find("stop", in: host)
            XCTAssertNil(element(host, "vapor.settings.systemReadings"))
            for action in ["disclosure", "refresh", "result", "approvals", "optimize", "draft", "erase"] {
                XCTAssertNil(element(host, "vapor.health." + action))
            }
            try await press("stop", in: host)
            try await press("keep", in: host)
            XCTAssertEqual(calls, [status, start, status])
            try await press("stop", in: host)
            try await press("advanced", in: host)
            try await press("advanced", in: host)
            _ = try await find("stop", in: host)
            XCTAssertNil(element(host, "vapor.health.erase"))
            try await press("stop", in: host)
            try await press("erase", in: host)
            _ = try await find("enable", in: host)
            XCTAssertEqual(calls, [status, start, status, status, stop, status])
            XCTAssertFalse(enabled)
            XCTAssertFalse(window.isVisible)
            XCTAssertLessThanOrEqual(host.fittingSize.width, width + 1)
        }
    }

    // spec[verify health.development.local]
    func testRetryReadsTheSettingWithoutRepeatingAnUnconfirmedWrite() async throws {
        let off = try DisabledHealthHistory.empty.report()
        var calls = [[String]]()
        let window = settings(width: 286) { args in
            calls.append(args)
            switch calls.count {
            case 1: return Data("broken".utf8)
            case 2: return off
            case 3: throw CocoaError(.fileReadUnknown)
            default: return LocalHealthExample.data
            }
        }
        defer { window.close() }
        let host = try XCTUnwrap(window.contentView)
        try await press("advanced", in: host)
        try await press("retry", in: host)
        try await press("enable", in: host)
        try await press("retry", in: host)
        _ = try await find("stop", in: host)
        XCTAssertEqual(calls, [status, status, start, status])
        XCTAssertNil(element(host, "vapor.health.retry"))
    }
}
