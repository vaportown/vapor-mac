// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

extension SnapshotRenderer {
    // spec[verify app.native.local+3] spec[verify app.share.definition]
    static func renderApps(to folder: URL, baseNow: UInt64) throws -> [String] {
        let journey = try AppsJourney()
        defer { try? journey.close() }
        let store = makeStore(nowSecs: baseNow, tasks: [], browserTabs: [])
        store.state.accounts = []
        // Share the library across visits. Each window owns its navigation and accessibility tree.
        @MainActor func appsWindow() -> some View {
            makeMainWindow(store: store) { model, _ in
                model.apps = journey.model
                model.pane = .apps
            }.environment(\.accessibilityEnabled, true)
        }

        @MainActor func press(_ id: String, in host: NSView, inScroll: Bool = false) throws {
            let node = try element(in: host, id: "vapor.apps." + id, inScroll: inScroll, enabled: true)
            guard node.accessibilityPerformPress?() == true else { throw NativeAppsError("Could not press " + id) }
        }
        @MainActor func check(_ scene: AppsJourney.Scene) throws {
            guard journey.matches(scene) else { throw NativeAppsError("Unexpected app state for " + scene.rawValue) }
        }

        let empty = folder.appendingPathComponent("apps-empty.png")
        let items = folder.appendingPathComponent("apps-items.png")
        let design = folder.appendingPathComponent("apps-design.png")
        let share = folder.appendingPathComponent("apps-share.png")
        try renderPNG(view: appsWindow(), to: empty, size: MainWindowMetrics.minimumSize) { host in
            _ = try element(in: host, id: "vapor.apps.new", inScroll: true, enabled: true)
            _ = try element(in: host, id: "vapor.apps.open", inScroll: true)
            try check(.empty)
        }
        try renderPNG(view: appsWindow(), to: items, size: MainWindowMetrics.defaultSize) { host in
            // The second window reloads the library. A busy library skips population.
            _ = try element(in: host, id: "vapor.apps.new", inScroll: true, enabled: true)
            try check(.empty)
            // Creating, signing, and reopening the fixture on disk can take
            // longer than a control lookup. Start looking only once it is ready.
            var populated = false
            let task = Task { @MainActor in
                await journey.populate()
                populated = true
            }
            defer { task.cancel() }
            let deadline = ContinuousClock.now + .seconds(12)
            while !populated && ContinuousClock.now < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            guard populated else { throw NativeAppsError("Timed out preparing the reading list") }
            guard journey.model.error == nil else { throw NativeAppsError("Could not prepare the reading list") }
            try press("row", in: host, inScroll: true)
            _ = try element(in: host, id: "vapor.apps.add", inScroll: true)
            _ = try element(in: host, text: "Next", inScroll: true)
            _ = try element(in: host, text: "Read", inScroll: true)
            try check(.items)
        }
        let compact = MainWindowMetrics.compactPreviewSize
        try renderPNG(view: appsWindow(), to: share, size: compact) { host in
            try press("edit", in: host, inScroll: true)
            _ = try element(in: host, id: "vapor.apps.layout.tag", inScroll: true)
            try check(.design)
            try writePNG(host, to: design, size: compact)
            try press("back", in: host)
            try press("share", in: host)
            _ = try element(in: host, id: "vapor.apps.confirm", text: "Share app", inScroll: true)
            try check(.share)
        }
        return [empty.path, items.path, design.path, share.path]
    }
}
#endif
