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
        // A cached empty snapshot from one window can appear ready before
        // the next window's load even starts. Give the empty preview its own
        // model. The item, design and share views continue the same visit.
        let preview = try AppsJourney()
        defer { try? preview.close() }
        @MainActor func appsWindow(_ visit: AppsJourney) -> some View {
            makeMainWindow(store: store) { model, _ in
                model.apps = visit.model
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
        @MainActor func waitForLibrary(_ visit: AppsJourney, in host: NSView) throws {
            _ = try element(in: host, id: "vapor.apps.new", inScroll: true, enabled: true, timeout: .seconds(12))
            guard visit.matches(.empty) else { throw NativeAppsError("Expected an empty library") }
        }

        let empty = folder.appendingPathComponent("apps-empty.png")
        let items = folder.appendingPathComponent("apps-items.png")
        let design = folder.appendingPathComponent("apps-design.png")
        let share = folder.appendingPathComponent("apps-share.png")
        try renderPNG(view: appsWindow(preview), to: empty, size: MainWindowMetrics.minimumSize) { host in
            try waitForLibrary(preview, in: host)
            _ = try element(in: host, id: "vapor.apps.open", inScroll: true)
        }
        try renderPNG(view: appsWindow(journey), to: items, size: MainWindowMetrics.defaultSize) { host in
            try waitForLibrary(journey, in: host)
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
            try press("row", in: host, inScroll: true)
            _ = try element(in: host, id: "vapor.apps.add", inScroll: true)
            _ = try element(in: host, text: "Next", inScroll: true)
            _ = try element(in: host, text: "Read", inScroll: true)
            try check(.items)
        }
        let compact = MainWindowMetrics.compactPreviewSize
        try renderPNG(view: appsWindow(journey), to: share, size: compact) { host in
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
