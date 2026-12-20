// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import AppKit
import SwiftUI
import VaporUI

extension SnapshotRenderer {
    /// Run the actual copy buttons with a synthetic pasteboard. Refuse
    /// the first copy to exercise manual entry and a successful retry.
    static func renderOpenCode(to folder: URL, baseNow: UInt64) throws -> [String] {
        let store = makeStore(nowSecs: baseNow, tasks: [], dispatchPrompt: "Keep this draft")
        store.state.accounts = []
        let paths = ["manual", "local", "paid"].map { folder.appendingPathComponent("opencode-\($0).png") }
        let size = CGSize(width: 320, height: 176)
        var writes = [String]()
        let view = OpenCodeSetup(store: store) { command in
            writes.append(command)
            return writes.count > 1
        }
        .padding(16)
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .background(VaporTheme.panelBg)
        .environment(\.accessibilityEnabled, true)
        try renderPNG(view: view, to: paths[2], size: size) { host in
            @MainActor func copy(_ source: String, _ expected: String) throws {
                let control = try element(in: host, id: "vapor.opencode.\(source)", enabled: true)
                guard control.accessibilityPerformPress?() == true else { throw CocoaError(.fileReadCorruptFile) }
                _ = try element(in: host, text: expected)
            }
            try copy("local", "Copy failed. In your project folder, type\nvapor opencode --local")
            try writePNG(host, to: paths[0], size: size)
            try copy("local", "Copied. Run this in your project folder\nvapor opencode --local")
            try writePNG(host, to: paths[1], size: size)
            try copy("paid", "Copied. Run this in your project folder\nvapor opencode --auto")
            guard writes == ["vapor opencode --local", "vapor opencode --local", "vapor opencode --auto"],
                  store.dispatchPrompt == "Keep this draft", store.state.accounts.isEmpty, !store.allowConnections
            else { throw CocoaError(.fileReadCorruptFile) }
        }
        return paths.map(\.path)
    }
}
#endif
