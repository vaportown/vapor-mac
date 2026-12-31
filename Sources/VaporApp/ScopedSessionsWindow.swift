// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

/// Select the reader process before AppDelegate constructs the management store.
enum ScopedSessionsLaunch: Equatable {
    case choose
    case profile(URL)
    case invalid

    init?(arguments: [String]) {
        let rest = arguments.dropFirst()
        guard rest.contains("--sessions-view") else { return nil }
        guard rest.first == "--sessions-view" else { self = .invalid; return }
        switch rest.count {
        case 1: self = .choose
        case 2:
            guard let path = rest.last, !path.isEmpty, !path.hasPrefix("--") else { self = .invalid; return }
            self = .profile(URL(fileURLWithPath: path))
        default: self = .invalid
        }
    }
}

@MainActor
final class ScopedSessionsWindow: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let profileURL: URL?
    private var window: NSWindow?

    init(profileURL: URL?) {
        self.profileURL = profileURL
    }

    static func run(_ launch: ScopedSessionsLaunch) {
        let url: URL?
        switch launch {
        case .choose:
            url = nil
        case .profile(let file):
            url = file
        case .invalid:
            FileHandle.standardError.write(Data("Usage: Vapor --sessions-view [PROFILE]\n".utf8))
            exit(64)
        }
        VaporFonts.register()
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = ScopedSessionsWindow(profileURL: url)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let window = Self.make(profileURL: profileURL)
        window.delegate = self
        self.window = window
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    static func make(profileURL: URL?) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 480),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "Sessions View"
        window.minSize = NSSize(width: 296, height: 230)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.contentViewController = NSHostingController(rootView: ScopedSessionsWindowContent(profileURL: profileURL))
        return window
    }

    func windowWillClose(_ notification: Notification) { window?.contentViewController = nil }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@MainActor
struct ScopedSessionsWindowContent: View {
    private struct Selection {
        let url: URL
        let id = UUID()
    }
    @State private var selected: Selection?

    init(profileURL: URL?) {
        _selected = State(initialValue: profileURL.map { Selection(url: $0) })
    }

    // Opening a form cannot authorize a later write. Check the same Mac again
    // before each CLI operation, including recovery through the saved receipt.
    // spec[ref ui.selection.exact-source+2]
    static func modelAvailability(
        on host: String,
        requirePerson: @MainActor () throws -> Void = { try CloudHostLinker.requirePerson() },
        fetch: @MainActor () async throws -> DaemonFeatures? = {
            try await VaporClient(mode: .local(.defaultLocal)).fetchFeatures()
        }
    ) async -> ScopedFuelDisclosure.Availability {
        do {
            try Task.checkCancellation()
            try requirePerson()
            guard let meta = try await fetch(), !Task.isCancelled,
                  meta.host?.utf8.elementsEqual(host.utf8) == true else { return .unavailable }
            return meta.features.contains("selection-fuel-mark-disclosure-v1") ? .available : .update
        } catch { return .unavailable }
    }

    static let localModelDisclosure = ScopedFuelDisclosure(availability: { await modelAvailability(on: $0) }) { host, operation, body in
        guard await modelAvailability(on: host) == .available else { throw ScopedSessionsReaderError.unavailable }
        try Task.checkCancellation()
        return try await CloudHostLinker.runInstalledCLI(arguments: ["field", "selection", operation.rawValue, "--stdin"],
                                                          input: body, endpoint: .defaultLocal)
    }

    @concurrent private static func openProfile(_ url: URL, mount: String) async throws -> any ScopedSessionsReading {
        try ScopedSessionsReaders.local(profileURL: url, mount: mount)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let selected {
                ScopedSessionsView(scopeID: selected.id, openFuel: { fuel in
                    try await Task.detached { try ScopedFuelReaders.local(sessions: selected.url, fuel: fuel) }.value
                }, disclosure: Self.localModelDisclosure) { mount in
                    try await Self.openProfile(selected.url, mount: mount)
                }
            } else {
                Text("Sessions").font(VaporFont.bold(22)).accessibilityAddTraits(.isHeader)
                    .padding(16)
                Spacer()
            }
            Button(selected == nil ? "Open Sessions view…" : "Open another view…") {
                let panel = NSOpenPanel()
                panel.title = "Open a private Sessions view"
                panel.canChooseDirectories = false
                panel.allowsMultipleSelection = false
                panel.begin { response in
                    if response == .OK, let url = panel.url { selected = Selection(url: url) }
                }
            }
            .buttonStyle(VaporActionButtonStyle(compact: true))
            .padding(12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .foregroundStyle(VaporTheme.ink)
        .background(VaporTheme.panelBg)
        .vaporAppearance()
    }
}
