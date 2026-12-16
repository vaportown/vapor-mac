// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppIntents
import CoreMotion
import SwiftUI
import VaporMacCore
import VaporUI

@MainActor
@Observable
final class PhoneAvailability {
    static let shared = PhoneAvailability()
    private let motion = CMMotionActivityManager()
    private let quietKey = "phone.quietUntil"
    private let drivingKey = "phone.quietInCar"
    private(set) var until: Date?
    private(set) var drivingEnabled = false
    private(set) var inCar = false
    private var monitoring = false

    private init() {
        until = UserDefaults.standard.object(forKey: quietKey) as? Date
        drivingEnabled = UserDefaults.standard.bool(forKey: drivingKey)
    }

    static func reset() {
        shared.setQuiet(false)
        shared.setDriving(false)
    }

    func setQuiet(_ quiet: Bool) {
        until = quiet ? Date() + 3600 : nil
        UserDefaults.standard.set(until, forKey: quietKey)
    }

    func setDriving(_ enabled: Bool) {
        drivingEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: drivingKey)
        monitor(enabled)
    }

    func monitor(_ active: Bool) {
        guard active, drivingEnabled, !IOSReviewedSessions.isSelected,
              CMMotionActivityManager.isActivityAvailable() else {
            if monitoring { motion.stopActivityUpdates() }
            monitoring = false
            inCar = false
            return
        }
        guard !monitoring else { return }
        monitoring = true
        motion.startActivityUpdates(to: .main) { activity in
            let inCar = activity?.automotive == true && activity?.confidence == .high
            Task { @MainActor in
                guard self.monitoring else { return }
                self.inCar = inCar
            }
        }
    }

    func quiet(urgent: Bool) -> Bool {
        PhoneInterruption.quiet(now: Date(), until: until, inCar: inCar && CMMotionActivityManager.authorizationStatus() == .authorized, urgent: urgent)
    }
}

struct SetVaporQuiet: AppIntent {
    static let title: LocalizedStringResource = "Set quiet hour in Vapor"
    static let description = IntentDescription("Silence ordinary banners while Vapor is open, or restore them. Other apps and background alerts keep their settings.")
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    @Parameter(title: "Quiet for one hour") var quiet: Bool

    @MainActor
    func perform() async throws -> some IntentResult {
        guard !IOSReviewedSessions.isSelected else { throw MissionAutomationError.unavailable }
        PhoneAvailability.shared.setQuiet(quiet)
        return .result()
    }
}

struct IOSAvailabilitySettings: View {
    private let availability = PhoneAvailability.shared
    var body: some View {
        IOSGroup(title: "When to interrupt me") {
            TimelineView(.periodic(from: Date(), by: 30)) { clock in
                let quiet = (availability.until ?? .distantPast) > clock.date
                IOSActionRow(title: quiet ? "End quiet hour" : "Quiet for one hour",
                             detail: quiet ? availability.until?.formatted(date: .omitted, time: .shortened) : nil) {
                    availability.setQuiet(!quiet)
                }
            }
            if CMMotionActivityManager.isActivityAvailable() {
                IOSRowDivider()
                IOSActionRow(title: "Quiet during car trips", detail: availability.drivingEnabled ? "On" : "Off") {
                    availability.setDriving(!availability.drivingEnabled)
                }
                if availability.drivingEnabled && [.denied, .restricted].contains(CMMotionActivityManager.authorizationStatus()) {
                    Text("Motion access is off in iOS Settings.").font(IOSType.caption).padding(14)
                }
            }
            Text("While Vapor is open, quiet silences session taps and hides ordinary banners and sounds. Questions stay in Sessions. Use iOS Focus for background alerts. Shortcuts can set a quiet hour when a Focus starts or a Bluetooth device connects.")
                .font(IOSType.caption).foregroundStyle(VaporTheme.inkMuted).padding(14)
        }
    }
}
