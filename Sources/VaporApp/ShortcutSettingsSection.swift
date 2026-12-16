// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

/// Settings and onboarding share the same optional shortcut and recorder.
// spec[impl onboarding.shortcut.suggestion] spec[impl onboarding.shortcut.setting]
struct ShortcutSettingsSection: View {
    var controller: PanelShortcutController = .shared

    @State private var heldModifiers: ShortcutModifiers = []
    @State private var rejection: String?
    @State private var pendingReserved: (binding: ShortcutBinding, warning: String)?
    /// The recorder this view started. Only its owner listens and draws the recording
    /// state, so Settings open in the panel and the main window cannot share one.
    @State private var session = ShortcutRecorderSession()
    @State private var hostWindow: NSWindow?

    private var state: PanelShortcutState { controller.state }
    private var isRecordingHere: Bool { controller.isRecording && session.isActive }
    private var isSuggested: Bool {
        state.setting.binding?.sameKeys(as: .suggested) == true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Shortcut")
                .textCase(.uppercase)
                .font(VaporFont.regular(10))
                .tracking(0.8)
                .foregroundStyle(VaporTheme.inkSubtle)

            HStack(spacing: 10) {
                Text("Open Vapor from any app")
                    .font(VaporFont.regular(13))
                    .foregroundStyle(VaporTheme.ink)
                Spacer(minLength: 8)
                recorderField
            }

            // Keep the recorder and the suggestion together when the controls wrap.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    suggestionButton
                    recordButton
                    offButton
                }
                .fixedSize()
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        suggestionButton
                        recordButton
                    }
                    offButton
                }
                .fixedSize()
            }

            if isRecordingHere {
                note(rejection ?? "Press the new shortcut. Include Command, Control, or Option. Esc cancels.",
                     tint: rejection == nil ? VaporTheme.inkMuted : VaporTheme.warn)
                    .accessibilityIdentifier("vapor.settings.shortcut.hint")
            } else if let pendingReserved {
                callout(tone: VaporTheme.warn) {
                    note(pendingReserved.warning, tint: VaporTheme.inkMuted)
                    HStack(spacing: 8) {
                        Button("Use \(pendingReserved.binding.displayString)") {
                            finish(.binding(pendingReserved.binding))
                        }
                        .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                        .accessibilityIdentifier("vapor.settings.shortcut.useReserved")
                        Button("Cancel") {
                            self.pendingReserved = nil
                        }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                        .accessibilityIdentifier("vapor.settings.shortcut.cancelReserved")
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("vapor.settings.shortcut.reserved")
            } else if let failure = state.failure {
                callout(tone: VaporTheme.err) {
                    note(failure.message, tint: VaporTheme.ink)
                }
                .accessibilityIdentifier("vapor.settings.shortcut.failure")
            } else if !controller.hasSavedChoice {
                note("Already use \(VaporShortcut.suggestedPanel.symbols) in another app? Choose a different shortcut.", tint: VaporTheme.inkMuted)
                    .accessibilityIdentifier("vapor.settings.shortcut.suggestionNote")
            } else if state.setting == .off {
                note("The shortcut is off. Click the menu bar icon to open Vapor.", tint: VaporTheme.inkMuted)
                    .accessibilityIdentifier("vapor.settings.shortcut.offNote")
            } else {
                // macOS lets two apps register the same keys and gives no error, so Vapor
                // cannot detect that clash.
                note("If another app uses the same shortcut, the keys may not reach Vapor.", tint: VaporTheme.inkSubtle)
                    .accessibilityIdentifier("vapor.settings.shortcut.sharedNote")
            }
        }
        .background(HostWindowReader { hostWindow = $0 })
        .onChange(of: controller.isRecording) { _, recording in
            // Something else ended recording (the app resigned active, another Settings
            // view, or another choice). Remove this view’s monitor too.
            if !recording { session.stop() }
        }
        .onDisappear { stopRecording() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.settings.shortcut")
    }

    private var recordButton: some View {
        Button(isRecordingHere ? "Cancel" : (state.setting == .off ? "Choose shortcut" : "Change shortcut")) {
            if isRecordingHere { stopRecording() } else { startRecording() }
        }
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
        // The other Settings view (panel or main window) is recording.
        .disabled(controller.isRecording && !isRecordingHere)
        .accessibilityIdentifier("vapor.settings.shortcut.record")
    }

    private var suggestionButton: some View {
        Button("Use \(VaporShortcut.suggestedPanel.symbols)") {
            finish(.suggested)
        }
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
        .disabled(isSuggested && state.failure == nil && !isRecordingHere)
        .accessibilityLabel("Use \(VaporShortcut.suggestedPanel.spoken)")
        .accessibilityIdentifier("vapor.settings.shortcut.suggested")
    }

    private var offButton: some View {
        Button(state.setting == .off ? "Use menu bar only" : "Turn off shortcut") {
            finish(.off)
        }
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
        .disabled(state.setting == .off && controller.hasSavedChoice && state.failure == nil && !isRecordingHere)
        .accessibilityIdentifier("vapor.settings.shortcut.off")
    }

    @ViewBuilder
    private var recorderField: some View {
        Group {
            if isRecordingHere {
                Text(heldModifiers.isEmpty ? "Type shortcut" : heldModifiers.symbols)
                    .font(VaporFont.regular(11.5))
                    .foregroundStyle(VaporTheme.ink)
                    .padding(.horizontal, 8)
                    .frame(minHeight: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(VaporTheme.fieldBg)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(VaporTheme.focusRing, lineWidth: 1)
                    )
                    .accessibilityLabel("Recording shortcut")
            } else if let binding = state.shownBinding {
                VaporKeycapGroup(binding.chord)
                    .fixedSize()
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(binding.spokenName)
            } else {
                Text("Off")
                    .font(VaporFont.regular(11.5))
                    .foregroundStyle(VaporTheme.inkSubtle)
            }
        }
        .onTapGesture { if !isRecordingHere { startRecording() } }
        .help("Click to record a new shortcut")
        .accessibilityIdentifier("vapor.settings.shortcut.current")
    }

    private func note(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(VaporFont.reading(11.5))
            .foregroundStyle(tint)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func callout<Content: View>(tone: Color, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            content()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(tone.opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(tone.opacity(0.32), lineWidth: 0.5)
        )
    }

    // MARK: - Recording

    private func startRecording() {
        guard let hostWindow, !controller.isRecording else { return }
        pendingReserved = nil
        rejection = nil
        heldModifiers = []
        controller.beginRecording(in: hostWindow)
        session.start(in: hostWindow, handle: { handle($0) }, onEnd: { stopRecording() })
    }

    /// Ends this view's recording. A view that does not own the recording leaves the
    /// controller alone.
    private func stopRecording() {
        let owned = session.isActive
        session.stop()
        heldModifiers = []
        rejection = nil
        if owned { controller.endRecording() }
    }

    private func finish(_ setting: PanelShortcutSetting) {
        stopRecording()
        pendingReserved = nil
        controller.set(setting)
    }

    /// Key presses in the recorder's window, while it listens.
    private func handle(_ event: NSEvent) -> NSEvent? {
        guard isRecordingHere else { return event }
        let modifiers = ShortcutKeycaps.modifiers(from: event.modifierFlags)
        if event.type == .flagsChanged {
            heldModifiers = modifiers
            return event
        }
        let keyCode = UInt32(event.keyCode)
        let outcome = ShortcutRecorder.interpret(
            keyCode: keyCode,
            modifiers: modifiers,
            character: KeyboardLayoutLabels.character(for: keyCode) ?? event.characters(byApplyingModifiers: [])
        )
        switch outcome {
        case .waiting:
            break
        case .cancel:
            stopRecording()
        case .rejected(let reason):
            rejection = reason.message
        case .confirmReserved(let binding, let reserved):
            stopRecording()
            pendingReserved = (binding, reserved.warning(for: binding))
        case .accept(let binding):
            finish(.binding(binding))
        }
        return nil
    }
}

/// The key monitor and window observers of one recording. It listens only to its own
/// window and ends when that window loses key status or closes.
@MainActor
final class ShortcutRecorderSession {
    // Read in the nonisolated deinit; written only on the main actor.
    private nonisolated(unsafe) var monitor: Any?
    private nonisolated(unsafe) var observers: [NSObjectProtocol] = []
    private weak var window: NSWindow?

    var isActive: Bool { monitor != nil }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    func start(in window: NSWindow, handle: @escaping @MainActor (NSEvent) -> NSEvent?, onEnd: @escaping @MainActor () -> Void) {
        stop()
        self.window = window
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self, let window = self.window, event.window === window else { return event }
            return handle(event)
        }
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: nil) { _ in
                MainActor.assumeIsolated { onEnd() }
            })
        }
    }

    func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers = []
        window = nil
    }
}

/// Reports the window that hosts a SwiftUI view.
struct HostWindowReader: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = WindowTrackingView()
        view.onWindow = onWindow
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class WindowTrackingView: NSView {
        var onWindow: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let window = self.window
            DispatchQueue.main.async { [onWindow] in onWindow?(window) }
        }
    }
}

/// AppKit modifier conversion for a shortcut binding.
enum ShortcutKeycaps {
    static func modifiers(from flags: NSEvent.ModifierFlags) -> ShortcutModifiers {
        var modifiers: ShortcutModifiers = []
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.control) { modifiers.insert(.control) }
        return modifiers
    }
}
