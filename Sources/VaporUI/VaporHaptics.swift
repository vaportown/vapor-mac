// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporUITokens
#if os(iOS)
import CoreHaptics
import UIKit
#endif

/// Custom controls report what changed. UIKit chooses how it feels on this device.
/// spec[impl ui.surfaces.shared]
@MainActor
public enum VaporHaptics {
    public static let preferenceKey = "vapor.haptics.enabled"
    // A recording can begin while a pass is visible. Make that change visible
    // to SwiftUI even if the session itself has no new activity.
    @Observable fileprivate final class Microphone {
        var recording = false
    }

    private static let microphone = Microphone()
    public static var isRecording: Bool {
        get { microphone.recording }
        set { microphone.recording = newValue }
    }

    #if os(iOS)
    private static let supported = CHHapticEngine.capabilitiesForHardware().supportsHaptics
    private static let selection = UISelectionFeedbackGenerator()
    private static let impact = UIImpactFeedbackGenerator(style: .light)
    private static let notification = UINotificationFeedbackGenerator()

    private static var policy: VaporHapticPolicy {
        VaporHapticPolicy(enabled: UserDefaults.standard.object(forKey: preferenceKey) as? Bool ?? true,
                          active: UIApplication.shared.applicationState == .active,
                          recording: isRecording, supported: supported)
    }

    public static var canPlay: Bool { policy.canPlay }
    #endif

    public static func selectionChanged<Value: Equatable>(from before: Value?, to after: Value?) {
        if let change = VaporHapticEvent.selection(from: before, to: after) { play(change) }
    }

    static func actionsRevealed() { play(.actionsRevealed) }
    public static func completed() { play(.completed) }
    public static func failed() { play(.failed) }
    public static func needsYou() { play(.needsYou) }

    private static func play(_ event: VaporHapticEvent) {
        #if os(iOS)
        switch policy.pattern(for: event) {
        case .selection: selection.selectionChanged()
        case .lightImpact: impact.impactOccurred()
        case .success: notification.notificationOccurred(.success)
        case .error: notification.notificationOccurred(.error)
        case .warning: notification.notificationOccurred(.warning)
        case nil: break
        }
        #endif
    }
}

public extension View {
    func vaporPhoneAvailability(scenePhase: ScenePhase, signedIn: Bool, preview: Bool,
                                monitor: @escaping @MainActor (Bool) -> Void) -> some View {
        // Returning from Reviewed Sessions can remount the owner without changing scene phase.
        onChange(of: scenePhase == .active && signedIn, initial: true) { _, active in
            if !preview { monitor(active) }
        }
    }
}
