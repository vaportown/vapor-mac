// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import XCTest
import VaporUI

final class AdvancedSettingsTests: XCTestCase {
    @MainActor
    func testCollapsedSettingsDoNotBuildOrLayOutTheirTools() {
        var built = 0
        let details = { built += 1; return Color.clear.frame(height: 128) }
        func section(_ open: Bool) -> some View {
            VaporAdvancedSettings("Connection and diagnostics", expanded: .constant(open), content: details).frame(width: 300)
        }
        let view = NSHostingView(rootView: section(false))
        view.frame = CGRect(x: 0, y: 0, width: 300, height: 400)
        view.layoutSubtreeIfNeeded()
        let collapsed = view.fittingSize.height
        XCTAssertEqual(built, 0)
        view.rootView = section(true)
        view.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(view.fittingSize.height, collapsed + 110)
        XCTAssertGreaterThan(built, 0)
        view.rootView = section(false)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.fittingSize.height, collapsed, accuracy: 1)
    }
}
