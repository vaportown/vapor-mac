// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

/// Select the reader process before AppDelegate constructs the management store.
enum ScopedSessionsLaunch: Equatable {
    case choose
    case profile(URL)
    case layout(profile: URL, document: URL)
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
        case 4:
            let values = Array(rest)
            guard values[2] == "--layout", !values[1].isEmpty, !values[3].isEmpty,
                  !values[1].hasPrefix("--"), !values[3].hasPrefix("--") else { self = .invalid; return }
            self = .layout(profile: URL(fileURLWithPath: values[1]), document: URL(fileURLWithPath: values[3]))
        default: self = .invalid
        }
    }
}

@MainActor
final class ScopedSessionsWindow: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let profileURL: URL?
    private let layout: ScopedSessionsLayoutSource
    private var window: NSWindow?

    init(profileURL: URL?, layout: ScopedSessionsLayoutSource) {
        self.profileURL = profileURL
        self.layout = layout
    }

    static func run(_ launch: ScopedSessionsLaunch) {
        let url: URL?
        let layout: ScopedSessionsLayoutSource
        switch launch {
        case .choose:
            url = nil
            layout = MainWindowModel.scopedSessionsPresentation(defaults: .standard)
        case .profile(let file):
            url = file
            layout = MainWindowModel.scopedSessionsPresentation(defaults: .standard)
        case .layout(let profile, let document):
            url = profile
            layout = .file(document)
        case .invalid:
            FileHandle.standardError.write(Data("Usage: Vapor --sessions-view [PROFILE [--layout DOCUMENT]]\n".utf8))
            exit(64)
        }
        VaporFonts.register()
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = ScopedSessionsWindow(profileURL: url, layout: layout)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let window = Self.make(profileURL: profileURL, layout: layout)
        window.delegate = self
        self.window = window
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    static func make(profileURL: URL?, layout: ScopedSessionsLayoutSource) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 480),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "Sessions View"
        window.minSize = NSSize(width: 296, height: 230)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.contentViewController = NSHostingController(rootView: ScopedSessionsWindowContent(profileURL: profileURL, layout: layout))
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
    let layout: ScopedSessionsLayoutSource

    init(profileURL: URL?, layout: ScopedSessionsLayoutSource = .shipped) {
        _selected = State(initialValue: profileURL.map { Selection(url: $0) })
        self.layout = layout
    }

    // Opening a form cannot authorize a later write. Check the same Mac again
    // before each CLI operation, including recovery through the saved receipt.
    // spec[impl ui.selection.exact-source]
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

    static let localField = ScopedFuelField { operation, body in
        try await CloudHostLinker.runInstalledCLI(arguments: ["field", "fuel-marks", operation.rawValue, "--stdin"],
                                                  input: body, endpoint: .defaultLocal)
    }

    @concurrent private static func openProfile(_ url: URL, mount: String) async throws -> any ScopedSessionsReading {
        try ScopedSessionsReaders.local(profileURL: url, mount: mount)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let selected {
                ScopedSessionsView(scopeID: selected.id, initialLayout: layout, openFuel: { fuel in
                    try await Task.detached { try ScopedFuelReaders.local(sessions: selected.url, fuel: fuel) }.value
                }, field: Self.localField, disclosure: Self.localModelDisclosure) { mount in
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
