// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporUI
import XCTest

@MainActor
final class PhoneAvailabilityLifecycleTests: XCTestCase {
    func testOwnerRemountAndAccountChangesWhileActive() {
        var updates: [Bool] = []
        @MainActor @ViewBuilder func root(_ phase: ScenePhase, owner: Bool = true, signedIn: Bool = true,
                                         preview: Bool = false) -> some View {
            if owner {
                Color.clear.vaporPhoneAvailability(scenePhase: phase, signedIn: signedIn, preview: preview) {
                    updates.append($0)
                }
            } else {
                Color.clear
            }
        }

        let frame = NSRect(x: 0, y: 0, width: 100, height: 100)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: root(.active))
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(updates, [true])

        // Reviewed Sessions explicitly stops monitoring before replacing the owner.
        host.rootView = root(.active, owner: false)
        host.layoutSubtreeIfNeeded()
        host.rootView = root(.active)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(updates, [true, true])

        updates.removeAll()
        host.rootView = root(.active, signedIn: false)
        host.layoutSubtreeIfNeeded()
        host.rootView = root(.active)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(updates, [false, true])

        updates.removeAll()
        for phase in [ScenePhase.inactive, .background, .active, .background] {
            host.rootView = root(phase)
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertEqual(updates, [false, true, false])

        updates.removeAll()
        host.rootView = root(.active, owner: false)
        host.layoutSubtreeIfNeeded()
        for phase in [ScenePhase.active, .background, .active] {
            host.rootView = root(phase, preview: true)
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertTrue(updates.isEmpty)
    }
}
