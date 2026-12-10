// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import AppKit
import CoreGraphics

/// Exercises the registered status button against the WindowServer on a dedicated UI runner.
@MainActor
enum MenuBarJourney {
    static var isRequested: Bool { outputDirectory != nil }

    private static var outputDirectory: URL? {
        guard let path = ProcessInfo.processInfo.environment["VAPOR_MAC_MENU_BAR_JOURNEY"], !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
        init(_ message: String) { self.message = message }
    }

    /// `microphone` reports the audio input opening or closing the way the store does.
    static func startIfRequested(button: NSStatusBarButton?, panel: @escaping @MainActor () -> NSPanel?,
                                 microphone: @escaping @MainActor (Bool) -> Void) {
        guard let outputDirectory else { return }
        Task { @MainActor in
            do {
                guard let button, button.action != nil, button.target != nil, let panel = panel() else {
                    throw Failure("The menu bar button has no action or panel.")
                }
                try await replay(button, panel: panel, directory: outputDirectory)
                try await replayRecordingMark(button, microphone: microphone, directory: outputDirectory)
                Foundation.exit(0)
            } catch {
                fputs("Menu bar journey failed: \(error.localizedDescription)\n", stderr)
                Foundation.exit(1)
            }
        }
    }

    private static func replay(_ button: NSStatusBarButton, panel: NSPanel, directory: URL) async throws {
        // Match a hidden LaunchServices launch. AppKit can still report a window ordered
        // in while the application is hidden. Check the WindowServer separately below.
        NSApp.hide(nil)
        try await wait("Vapor never entered the hidden launch state") { NSApp.isHidden }
        guard let screen = button.window?.screen ?? NSScreen.main else { throw Failure("No display for the status item") }
        button.performClick(nil)
        try await wait("First click did not present the offline panel") { isOnScreen(panel) }
        try await Task.sleep(for: .milliseconds(650))
        guard isOnScreen(panel), screen.visibleFrame.contains(panel.frame) else {
            throw Failure("The panel did not stay on its display: \(panel.frame), screen \(screen.visibleFrame)")
        }
        try capture(panel, file: directory.appendingPathComponent("01-open-hidden-app.png"))

        button.performClick(nil)
        try await wait("Second click left the panel up") { !isOnScreen(panel) }
        try await assertDismissalSticks(panel)

        button.performClick(nil)
        try await wait("The panel did not reopen") { isOnScreen(panel) }
        guard let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
            context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53) else {
            throw Failure("Could not create Escape for the panel")
        }
        NSApp.postEvent(escape, atStart: false)
        try await wait("Escape did not dismiss the panel") { !isOnScreen(panel) }
        try await assertDismissalSticks(panel)

        // Reproduce a WindowServer presentation failure after the ordinary status action.
        // Remove only this test process's panel, including any retry, until the main
        // window appears. A direct call to the recovery action would mask the regression.
        button.performClick(nil)
        try await wait("No usable window appeared when panel ordering was lost") {
            panel.orderOut(nil)
            return visibleMainWindow != nil
        }
        guard let main = visibleMainWindow else { throw Failure("The recovery window disappeared") }
        try capture(main, file: directory.appendingPathComponent("02-recovered-main-window.png"))
        main.performClose(nil)
        try await wait("The recovery window did not close") { visibleMainWindow == nil }
        try await assertDismissalSticks(panel)

        // An ordered, transparent panel can have a window number on the active display.
        panel.alphaValue = 0
        defer { panel.alphaValue = 1 }
        button.performClick(nil)
        try await wait("An ordered transparent panel failed to recover") { visibleMainWindow != nil }
        guard let recovered = visibleMainWindow else { throw Failure("The transparency recovery window disappeared") }
        try capture(recovered, file: directory.appendingPathComponent("03-transparent-panel-recovery.png"))
        print("Menu bar journey passed: hidden launch, offline panel, click and Escape dismissal, ordering loss, and transparent panel recovery.")
    }

    /// The red recording mark appears beside the icon while the input is held and goes when
    /// it is released.
    private static func replayRecordingMark(_ button: NSStatusBarButton, microphone: (Bool) -> Void,
                                            directory: URL) async throws {
        microphone(true)
        try await wait("The recording mark did not appear") { hasRecordingMark(button) }
        button.layoutSubtreeIfNeeded()
        button.displayIfNeeded()
        guard !button.bounds.isEmpty, let rep = button.bitmapImageRepForCachingDisplay(in: button.bounds) else {
            throw Failure("No status button bitmap")
        }
        button.cacheDisplay(in: button.bounds, to: rep)
        var red = false
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.alphaComponent > 0.5 else { continue }
                if color.redComponent > 0.6, color.greenComponent < 0.45, color.blueComponent < 0.45 { red = true }
            }
        }
        guard red else { throw Failure("The status button shows no red recording mark") }
        guard let png = rep.representation(using: .png, properties: [:]) else { throw Failure("Could not encode the button") }
        try png.write(to: directory.appendingPathComponent("04-recording-mark.png"), options: .atomic)
        microphone(false)
        try await wait("The recording mark stayed after the input closed") { !hasRecordingMark(button) }
        print("Menu bar journey passed: the recording mark follows the microphone.")
    }

    private static func hasRecordingMark(_ button: NSStatusBarButton) -> Bool {
        let title = button.attributedTitle
        var found = false
        title.enumerateAttribute(.attachment, in: NSRange(location: 0, length: title.length)) { value, _, _ in
            if value != nil { found = true }
        }
        return found
    }

    private static var visibleMainWindow: NSWindow? {
        NSApp.windows.first { $0.canBecomeMain && $0.title == "Vapor" && isOnScreen($0) }
    }

    private static func assertDismissalSticks(_ panel: NSPanel) async throws {
        try await Task.sleep(for: .milliseconds(650))
        guard !isOnScreen(panel), visibleMainWindow == nil else {
            throw Failure("A deliberate dismissal was undone by deferred recovery.")
        }
    }

    private static func wait(_ failure: String, until satisfied: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !satisfied() {
            guard ContinuousClock.now < deadline else { throw Failure(failure) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private static func isOnScreen(_ window: NSWindow) -> Bool {
        guard !NSApp.isHidden, window.isVisible, window.isOnActiveSpace,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return false }
        return list.contains { entry in
            entry[kCGWindowNumber as String] as? Int == window.windowNumber &&
                entry[kCGWindowOwnerPID as String] as? Int32 == ProcessInfo.processInfo.processIdentifier &&
                (entry[kCGWindowAlpha as String] as? Double ?? 0) > 0
        }
    }

    private static func capture(_ window: NSWindow, file: URL) throws {
        guard let view = window.contentView, !view.bounds.isEmpty else { throw Failure("No window content") }
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw Failure("No window bitmap") }
        view.cacheDisplay(in: view.bounds, to: rep)
        // A window number and a solid backing layer can both exist without any UI.
        // Require legible foreground pixels as well as a dark background in its content.
        var darkest: CGFloat = 1
        var brightest: CGFloat = 0
        for y in stride(from: 0, to: rep.pixelsHigh, by: 5) {
            for x in stride(from: 0, to: rep.pixelsWide, by: 5) {
                guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceGray), color.alphaComponent > 0.9 else { continue }
                darkest = min(darkest, color.whiteComponent)
                brightest = max(brightest, color.whiteComponent)
            }
        }
        guard brightest - darkest > 0.25 else { throw Failure("The visible window contains no foreground contrast.") }
        guard let png = rep.representation(using: .png, properties: [:]) else { throw Failure("Could not encode the window") }
        try png.write(to: file, options: .atomic)
    }
}
#endif
