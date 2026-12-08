import AppKit
import Foundation
import Observation
import VaporMacCore

/// The stored global shortcut and its registration. Settings changes it, the app
/// delegate starts it, and any copy that names the shortcut reads `shownBinding`.
@MainActor
@Observable
final class PanelShortcutController {
    static let shared = PanelShortcutController()

    private(set) var state: PanelShortcutState
    /// The Settings recorder is listening.
    private(set) var isRecording = false
    /// The window the recorder listens in. Other key monitors pass that window's key
    /// presses through while recording, so Escape and typed letters reach the recorder.
    @ObservationIgnored private(set) weak var recordingWindow: NSWindow?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var hotkey: GlobalHotkey?
    @ObservationIgnored var onStateChange: ((PanelShortcutState) -> Void)?
    @ObservationIgnored var log: ((String, String) -> Void)?

    @ObservationIgnored private nonisolated(unsafe) var resignObserver: NSObjectProtocol?
    @ObservationIgnored private nonisolated(unsafe) var notificationCenter: NotificationCenter

    init(defaults: UserDefaults = .standard, notificationCenter: NotificationCenter = .default) {
        self.defaults = defaults
        self.notificationCenter = notificationCenter
        let data = defaults.data(forKey: PanelShortcutSetting.defaultsKey)
        var setting = PanelShortcutSetting.decode(data) ?? .default
        if let binding = setting.binding {
            setting = .binding(KeyboardLayoutLabels.relabel(binding))
        }
        state = PanelShortcutState(setting: setting)
        // Leaving Vapor ends recording, so the global shortcut is never left suspended.
        // AppKit posts this on the main thread.
        resignObserver = notificationCenter.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.endRecording() }
        }
    }

    deinit {
        if let resignObserver {
            notificationCenter.removeObserver(resignObserver)
        }
    }

    var shownBinding: ShortcutBinding? { state.shownBinding }

    /// Registers the stored shortcut. Until this runs (in renderers and tests) the
    /// controller only reports the stored setting.
    func start(onTrigger: @escaping @MainActor () -> Void) {
        guard hotkey == nil else { return }
        hotkey = GlobalHotkey(onTrigger: onTrigger)
        apply(state.setting, persist: false)
    }

    func stop() {
        hotkey?.unregister()
        hotkey = nil
    }

    /// Applies a new setting. A binding that registers is stored; one that macOS refuses
    /// is reported and the previous shortcut stays registered and stored.
    func set(_ setting: PanelShortcutSetting) {
        if isRecording { endRecording() }
        apply(setting, persist: true)
    }

    func restoreDefault() {
        set(.default)
    }

    /// Whether the recorder owns a key press in `window`.
    func isRecording(in window: NSWindow?) -> Bool {
        isRecording && window != nil && window === recordingWindow
    }

    func beginRecording(in window: NSWindow? = nil) {
        guard !isRecording else { return }
        isRecording = true
        recordingWindow = window
        hotkey?.suspend()
    }

    func endRecording() {
        guard isRecording else { return }
        isRecording = false
        recordingWindow = nil
        guard let hotkey else { return }
        let restoring = hotkey.binding
        if let reason = hotkey.resume(), let restoring {
            state.active = nil
            state.failure = PanelShortcutFailure(attempted: restoring, reason: reason, kept: nil)
            log?("shortcut_restore_failed", "\(restoring.displayString) \(reason.logDescription)")
            onStateChange?(state)
        }
    }

    private func apply(_ setting: PanelShortcutSetting, persist: Bool) {
        let before = state
        if let hotkey {
            state.apply(setting, replace: { hotkey.rebind($0) }, clear: { _ = hotkey.rebind(nil) })
        } else {
            // Not started: store the choice so the next launch registers it.
            state.setting = setting
            state.failure = nil
        }
        if persist, state.setting != before.setting {
            defaults.set(state.setting.encoded(), forKey: PanelShortcutSetting.defaultsKey)
        }
        if let failure = state.failure {
            log?("shortcut_register_failed", "\(failure.attempted.displayString) \(failure.reason.logDescription)")
        } else if state != before || !persist {
            log?("shortcut_registered", state.active?.displayString ?? "off")
        }
        onStateChange?(state)
    }
}
