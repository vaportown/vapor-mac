// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Dispatch
import VaporMacPackageDiscoveredTests
import XCTest

@main
// SwiftPM marks its generated discovery function deprecated to allow tests of deprecated APIs.
@available(*, deprecated, message: "Match SwiftPM's generated XCTest entry point.")
struct LinuxBudgetMain {
    static func main() {
        // Linux XCTest runs the loop in 100 ms slices while waiting for async setup and
        // teardown. A completion just before the loop starts can miss its wake-up.
        // Give the main queue another event. XCTest still decides when each wait ends.
        let tick = DispatchSource.makeTimerSource(queue: .main)
        tick.schedule(deadline: .now() + .milliseconds(2), repeating: .milliseconds(2))
        tick.setEventHandler {}
        tick.activate()
        withExtendedLifetime(tick) {
            XCTMain(__allDiscoveredTests()) as Never
        }
    }
}
