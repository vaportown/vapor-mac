// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import AppKit
import SwiftUI
import VaporMacCore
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
        return paths.map(\.path) + (try renderProjectReview(to: folder, store: store))
    }

    private static func renderProjectReview(to folder: URL, store: PoolStore) throws -> [String] {
        let files = ["folder", "charge", "requested", "uncertain", "check", "upgrade"].map {
            folder.appendingPathComponent("opencode-\($0).png")
        }
        let compact = CGSize(width: 320, height: 482)
        let wide = CGSize(width: 512, height: 388)
        var calls: [OpenCodeSource] = []
        var picked = 0
        var clipboard = false
        let navigation = MainWindowModel(defaults: nil)
        navigation.showSettings(.general)

        func view() -> some View {
            VStack(alignment: .leading, spacing: 6) {
                OpenCodeSetup(store: store) { _ in clipboard = true; return false }
                OpenCodeProjectSetup(store: store, choose: {
                    picked += 1
                    return NearbyFolder.Root.fixture.url
                }, inspect: { _ in NearbyFolder.Root.fixture }, launch: { source, root, current in
                    guard root === NearbyFolder.Root.fixture, current() else { return .changed }
                    calls.append(source)
                    switch calls.count {
                    case 1: return .reviewRequired
                    case 2: return .requested
                    case 3: return .unconfirmed
                    default: return .manual
                    }
                })
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(VaporTheme.panelBg)
            .environment(navigation)
            .transaction { $0.disablesAnimations = true }
            .environment(\.accessibilityEnabled, true)
        }

        func press(_ suffix: String, in host: NSView) throws {
            let button = try element(in: host, id: "vapor.opencode." + suffix, enabled: true)
            guard button.accessibilityPerformPress?() == true else { throw failure("Cannot press " + suffix) }
        }
        func pick(in host: NSView) throws {
            try press("choose", in: host)
            do {
                _ = try element(in: host, text: "/fixture")
                _ = try element(in: host, id: "vapor.opencode.open.paid", enabled: true)
                _ = try element(in: host, id: "vapor.opencode.open.local", enabled: true)
            } catch {
                throw failure("Project review did not expose the path and both services. " + chapterText(in: host).joined(separator: " / "))
            }
        }
        try renderPNG(view: view(), to: files[2], size: compact) { host in
            try press("project", in: host)
            try pick(in: host)
            let stale = try element(in: host, id: "vapor.opencode.open.paid", enabled: true)
            navigation.settingsSection = .accounts
            navigation.settingsSection = .general
            _ = stale.accessibilityPerformPress?()
            _ = try element(in: host, id: "vapor.opencode.project", enabled: true, excluding: "vapor.opencode.folder")
            if (try? element(in: host, id: "vapor.opencode.choose", enabled: true, timeout: .zero)) == nil {
                try press("project", in: host)
            }
            try pick(in: host)
            guard calls.isEmpty else { throw failure("Choosing a folder launched a client") }
            try writePNG(host, to: files[0], size: compact)
            try press("open.paid", in: host)
            _ = try element(in: host, text: "Run vapor opencode usage. If still paused, check OpenRouter activity before running vapor opencode resolve. Confirming a missing receipt counts the full reservation against your weekly limit.")
            guard calls == [.paid] else { throw failure("A refused charge must not select Ollama") }
            try writePNG(host, to: files[1], size: compact)
            try press("open.local", in: host)
            _ = try element(in: host, id: "vapor.opencode.done", enabled: true)
            _ = try element(in: host, text: "Terminal reached the folder. Continue there to choose an Ollama model and review the project.")
        }
        try renderPNG(view: view(), to: files[3], size: wide) { host in
            try press("project", in: host)
            try pick(in: host)
            try press("open.paid", in: host)
            _ = try element(in: host, text: "A terminal may have opened. Check Terminal before trying again.")
            _ = try element(in: host, id: "vapor.opencode.checked", enabled: true)
        }
        func requireReview(in host: NSView) throws {
            _ = try element(in: host, text: "If OpenCode is waiting, continue in that window.")
            for action in ["local", "paid", "project", "choose", "open.local", "open.paid"] {
                _ = try element(in: host, id: "vapor.opencode.checked", enabled: true,
                                excluding: "vapor.opencode." + action)
            }
            guard calls == [.paid, .local, .paid], picked == 3, !clipboard else {
                throw failure("Leaving General repeated setup")
            }
        }
        let welcome = OpenCodeSetup(store: store) { _ in clipboard = true; return false }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(VaporTheme.panelBg)
            .environment(\.accessibilityEnabled, true)
        try renderPNG(view: welcome, to: files[4], size: CGSize(width: 320, height: 176)) { host in
            try requireReview(in: host)
        }
        try renderPNG(view: view(), to: files[5], size: wide) { host in
            try requireReview(in: host)
            try press("checked", in: host)
            try press("project", in: host)
            try pick(in: host)
            guard calls == [.paid, .local, .paid] else { throw failure("A late reply repeated setup") }
            try press("open.local", in: host)
            _ = try element(in: host, text: "This CLI couldn’t confirm support for opening Terminal. Use a copy command above or update the Vapor CLI.")
            _ = try element(in: host, id: "vapor.opencode.local", enabled: true)
        }
        guard !clipboard, picked == 4, calls == [.paid, .local, .paid, .local],
              store.dispatchPrompt == "Keep this draft", store.state.accounts.isEmpty, !store.allowConnections
        else { throw failure("Terminal review changed the draft, clipboard or logins") }
        return files.map(\.path)
    }
}
#endif
