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
    /// The Settings recorder is listening. Key monitors pass every key press through
    /// untouched meanwhile, so Escape and typed letters reach the recorder.
    private(set) var isRecording = false

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var hotkey: GlobalHotkey?
    @ObservationIgnored var onStateChange: ((PanelShortcutState) -> Void)?
    @ObservationIgnored var log: ((String, String) -> Void)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let data = defaults.data(forKey: PanelShortcutSetting.defaultsKey)
        state = PanelShortcutState(setting: PanelShortcutSetting.decode(data) ?? .default)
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

    func beginRecording() {
        guard !isRecording else { return }
        isRecording = true
        hotkey?.suspend()
    }

    func endRecording() {
        guard isRecording else { return }
        isRecording = false
        guard let hotkey else { return }
        let restoring = hotkey.binding
        if let reason = hotkey.resume(), let restoring {
            state.active = nil
            state.failure = PanelShortcutFailure(attempted: restoring, reason: reason, kept: nil)
            log?("shortcut_restore_failed", "\(restoring.displayString) \(reason)")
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
            log?("shortcut_register_failed", "\(failure.attempted.displayString) \(failure.reason)")
        } else if state != before || !persist {
            log?("shortcut_registered", state.active?.displayString ?? "off")
        }
        onStateChange?(state)
    }
}
