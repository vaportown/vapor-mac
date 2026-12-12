// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporUI

/// Standalone public references open before the owner workspace and its services are initialized.
@MainActor
final class PublicWorkflowWindow: NSObject, NSApplicationDelegate {
    private let reference: String
    private var window: NSWindow?

    init(reference: String) {
        self.reference = reference
    }

    static func run(reference: String) {
        VaporFonts.register()
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = PublicWorkflowWindow(reference: reference)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let window = Self.make(reference: reference)
        self.window = window
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    static func make(reference: String) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 544, height: 560),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        window.title = "Workflow"
        window.minSize = NSSize(width: 280, height: 230)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.contentViewController = NSHostingController(
            rootView: PublicWorkflowView(link: reference))
        return window
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ application: NSApplication) -> Bool {
        true
    }
}
