// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporUI

@MainActor
final class OnDeviceWindow: NSObject, NSWindowDelegate {
    private let chat: OnDeviceChat
    private let menus = VaporOverlayCoordinator()
    private(set) var window: NSWindow?

    init(chat: OnDeviceChat) { self.chat = chat }

    func show() {
        let window = self.window ?? makeWindow()
        self.window = window
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        chat.focusEditor()
    }

    func windowWillClose(_ notification: Notification) {
        menus.dismiss()
        chat.confirmsClear = false
        window = nil
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 620),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "Vapor • On this Mac"
        window.titlebarAppearsTransparent = true
        window.backgroundColor = VaporTheme.panelNSColor
        window.contentMinSize = NSSize(width: 320, height: 400)
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.delegate = self
        let host = NSHostingView(rootView: OnDeviceWindowContent(chat: chat, menus: menus))
        host.wantsLayer = true
        host.layerContentsRedrawPolicy = .onSetNeedsDisplay
        window.contentView = host
        window.center()
        return window
    }
}

struct OnDeviceWindowContent: View {
    let chat: OnDeviceChat
    let menus: VaporOverlayCoordinator

    var body: some View {
        ZStack(alignment: .topLeading) {
            OnDeviceChatView(chat: chat, menus: menus)
            VaporMenuOverlayHost(coordinator: menus)
        }
        .environment(menus)
        .coordinateSpace(name: "vaporPanel")
    }
}
