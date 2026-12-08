import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

/// The Settings row for the global shortcut that opens the panel: the current keys, a
/// recorder, Restore default, Turn off, and the reason when macOS refuses a shortcut.
struct ShortcutSettingsSection: View {
    var controller: PanelShortcutController = .shared

    @State private var heldModifiers: ShortcutModifiers = []
    @State private var rejection: String?
    @State private var pendingReserved: (binding: ShortcutBinding, warning: String)?
    @State private var monitor: Any?

    private var state: PanelShortcutState { controller.state }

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

            HStack(spacing: 8) {
                Button(controller.isRecording ? "Cancel" : "Change shortcut") {
                    if controller.isRecording { stopRecording() } else { startRecording() }
                }
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                .accessibilityIdentifier("vapor.settings.shortcut.record")

                Button("Restore default") {
                    finish(.default)
                }
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                .disabled(state.setting == .default && state.failure == nil && !controller.isRecording)
                .accessibilityIdentifier("vapor.settings.shortcut.restoreDefault")

                Button("Turn off") {
                    finish(.off)
                }
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                .disabled(state.setting == .off && !controller.isRecording)
                .accessibilityIdentifier("vapor.settings.shortcut.off")
            }

            if controller.isRecording {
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
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("vapor.settings.shortcut.reserved")
            } else if let failure = state.failure {
                callout(tone: VaporTheme.err) {
                    note(failure.message, tint: VaporTheme.ink)
                }
                .accessibilityIdentifier("vapor.settings.shortcut.failure")
            } else if state.setting == .off {
                note("The shortcut is off. Click the menu bar icon to open Vapor.", tint: VaporTheme.inkMuted)
            }
        }
        .onDisappear { stopRecording() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.settings.shortcut")
    }

    @ViewBuilder
    private var recorderField: some View {
        Group {
            if controller.isRecording {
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
                VaporKeycapGroup(tokens: ShortcutKeycaps.tokens(for: binding))
                    .fixedSize()
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(binding.spokenName)
            } else {
                Text("Off")
                    .font(VaporFont.regular(11.5))
                    .foregroundStyle(VaporTheme.inkSubtle)
            }
        }
        .onTapGesture { if !controller.isRecording { startRecording() } }
        .help("Click to record a new shortcut")
        .accessibilityIdentifier("vapor.settings.shortcut.current")
    }

    private func note(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(VaporFont.regular(11.5))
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
        pendingReserved = nil
        rejection = nil
        heldModifiers = []
        controller.beginRecording()
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { event in
            handle(event)
        }
    }

    private func stopRecording() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        heldModifiers = []
        rejection = nil
        controller.endRecording()
    }

    private func finish(_ setting: PanelShortcutSetting) {
        stopRecording()
        pendingReserved = nil
        controller.set(setting)
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard controller.isRecording else { return event }
        let modifiers = ShortcutKeycaps.modifiers(from: event.modifierFlags)
        if event.type == .flagsChanged {
            heldModifiers = modifiers
            return event
        }
        let outcome = ShortcutRecorder.interpret(
            keyCode: UInt32(event.keyCode),
            modifiers: modifiers,
            character: event.characters(byApplyingModifiers: [])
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
        // Every key press while recording belongs to the recorder.
        return nil
    }
}

/// Keycap tokens and AppKit modifier conversion for a shortcut binding.
enum ShortcutKeycaps {
    static func tokens(for binding: ShortcutBinding) -> [VaporKeyToken] {
        var tokens: [VaporKeyToken] = []
        if binding.modifiers.contains(.control) { tokens.append(.text("⌃")) }
        if binding.modifiers.contains(.option) { tokens.append(.text("⌥")) }
        if binding.modifiers.contains(.shift) { tokens.append(.shift) }
        if binding.modifiers.contains(.command) { tokens.append(.command) }
        tokens.append(.text(binding.key))
        return tokens
    }

    static func modifiers(from flags: NSEvent.ModifierFlags) -> ShortcutModifiers {
        var modifiers: ShortcutModifiers = []
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.control) { modifiers.insert(.control) }
        return modifiers
    }
}
