// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

/// Drives the main window from inside the app, for unattended checks: it posts real key
/// and mouse events to the app's own window, so the event monitor, the text fields and
/// the buttons all run as they do for a person, and writes down what the window looked
/// like after each step. Because the events never leave the process it needs no
/// Accessibility grant. Asked for with `VAPOR_MAC_MAIN_WINDOW_SCRIPT=steps.json`; it
/// never runs otherwise.
///
/// A script is a JSON array of steps, each one of:
/// `{"key": "down"}` (also up, return, escape, delete, tab, or a single character, with
/// optional `"cmd"`, `"shift"`, `"option"`: true), `{"type": "text"}`,
/// `{"click": [x, y]}` (optional `"count": 2`, `"right": true`), `{"hover": [x, y]}`,
/// `{"wait": 0.4}`, `{"shot": "name"}`. Points are in the window's content, from its
/// top-left corner: a shot's pixel position divided by the screen's scale. SwiftUI
/// builds no accessibility tree without an assistive client attached, so elements
/// cannot be found by identifier from in here.
@MainActor
final class MainWindowDriver {
    private let controller: MainWindowController
    private let store: PoolStore
    private let outputDirectory: URL
    private var log: [[String: Any]] = []
    private var unknown = false

    init(controller: MainWindowController, store: PoolStore, outputDirectory: URL) {
        self.controller = controller
        self.store = store
        self.outputDirectory = outputDirectory
    }

    static func scriptPath(in environment: [String: String]) -> String? {
        guard let path = environment["VAPOR_MAC_MAIN_WINDOW_SCRIPT"], !path.isEmpty else { return nil }
        return path
    }

    func run(scriptAt path: String) async {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let steps = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
        else {
            record(step: ["error": "unreadable script"], note: "failed")
            finish()
            return
        }
        // Let the window open, connect and settle before the first step.
        try? await Task.sleep(for: .seconds(1.5))
        for step in steps {
            unknown = false
            await perform(step)
            try? await Task.sleep(for: .milliseconds(180))
            record(step: step, note: unknown ? "unknown step" : "ok")
        }
        finish()
    }

    private func finish() {
        let url = outputDirectory.appendingPathComponent("steps.json")
        if let data = try? JSONSerialization.data(withJSONObject: log, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: url, options: .atomic)
        }
        FileManager.default.createFile(atPath: outputDirectory.appendingPathComponent("done").path, contents: Data())
    }

    // MARK: - Steps

    private func perform(_ step: [String: Any]) async {
        guard let window = controller.window else { return }
        if let seconds = step["wait"] as? Double {
            try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
        } else if let name = step["shot"] as? String {
            controller.writeEvidence(to: outputDirectory.appendingPathComponent("\(name).png").path)
        } else if let text = step["type"] as? String {
            for character in text {
                postKey(String(character), keyCode: 0, flags: [], in: window)
                try? await Task.sleep(for: .milliseconds(25))
            }
        } else if let key = step["key"] as? String {
            var flags: NSEvent.ModifierFlags = []
            if step["cmd"] as? Bool == true { flags.insert(.command) }
            if step["shift"] as? Bool == true { flags.insert(.shift) }
            if step["option"] as? Bool == true { flags.insert(.option) }
            let (characters, keyCode) = Self.keyDescription(key)
            postKey(characters, keyCode: keyCode, flags: flags, in: window)
        } else if let at = step["click"] as? [Double], at.count == 2, let content = window.contentView {
            // A point in the window's content, in points from its top-left corner: the
            // same coordinates as a shot at half its pixel size.
            let point = NSPoint(x: at[0], y: content.bounds.height - at[1])
            let count = step["count"] as? Int ?? 1
            let right = step["right"] as? Bool == true
            for click in 1...max(1, count) {
                postClick(at: point, clickCount: click, in: window, right: right)
                try? await Task.sleep(for: .milliseconds(60))
            }
        } else if let at = step["hover"] as? [Double], at.count == 2, let content = window.contentView {
            let point = NSPoint(x: at[0], y: content.bounds.height - at[1])
            if let event = NSEvent.mouseEvent(
                with: .mouseMoved, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 0, pressure: 0
            ) {
                NSApp.postEvent(event, atStart: false)
            }
        } else {
            unknown = true
        }
    }

    private static func keyDescription(_ key: String) -> (String, UInt16) {
        switch key {
        case "down": return ("\u{F701}", MainWindowKeys.downArrow)
        case "up": return ("\u{F700}", MainWindowKeys.upArrow)
        case "return": return ("\r", MainWindowKeys.returnKey)
        case "escape": return ("\u{1B}", MainWindowKeys.escapeKey)
        case "delete": return ("\u{7F}", MainWindowKeys.deleteKey)
        case "tab": return ("\t", 48)
        default: return (key, 0)
        }
    }

    private func postKey(_ characters: String, keyCode: UInt16, flags: NSEvent.ModifierFlags, in window: NSWindow) {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(
                with: type,
                location: .zero,
                modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: keyCode
            ) else { continue }
            NSApp.postEvent(event, atStart: false)
        }
    }

    private func postClick(at point: NSPoint, clickCount: Int, in window: NSWindow, right: Bool = false) {
        let types: [NSEvent.EventType] = right ? [.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp]
        for type in types {
            guard let event = NSEvent.mouseEvent(
                with: type,
                location: point,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: clickCount,
                pressure: (type == .leftMouseDown || type == .rightMouseDown) ? 1 : 0
            ) else { continue }
            NSApp.postEvent(event, atStart: false)
        }
    }

    // MARK: - What the window shows

    private func record(step: [String: Any], note: String) {
        let model = controller.model
        let window = controller.window
        let selected = model.selectedTask(store)
        let pane: String = switch model.pane {
        case .mission: "mission"
        case .sessions: "sessions"
        case .newSession: "newSession"
        case .pool: "pool"
        case .forum: "forum"
        case .settings: "settings:\(model.settingsSection.rawValue)"
        }
        var entry: [String: Any] = [:]
        entry["step"] = step
        entry["note"] = note
        entry["pane"] = pane
        entry["selection"] = model.selection ?? ""
        entry["selected_title"] = selected.map { TaskPresentation.title($0) } ?? ""
        entry["filter"] = model.filter
        entry["filter_focused"] = model.isFilterFocused
        entry["renaming"] = model.renamingTaskId ?? ""
        entry["rename_draft"] = model.renameDraft
        entry["first_responder"] = window?.firstResponder.map { String(describing: type(of: $0)) } ?? ""
        entry["listed"] = model.ordered(store).map { $0.id }
        entry["prompt"] = store.dispatchPrompt
        entry["menu"] = controller.overlayCoordinator.activeMenu?.id ?? ""
        entry["notice"] = store.notice?.message ?? ""
        entry["key_window"] = window?.isKeyWindow ?? false
        entry["window_visible"] = window?.isVisible ?? false
        entry["app_active"] = NSApp.isActive
        entry["frontmost_is_self"] = NSWorkspace.shared.frontmostApplication?.processIdentifier
            == ProcessInfo.processInfo.processIdentifier
        entry["menu_items"] = NSApp.mainMenu?.items.count ?? -1
        entry["regular"] = NSApp.activationPolicy() == .regular
        entry["ticking"] = store.isMainWindowOpen
        log.append(entry)
    }
}
