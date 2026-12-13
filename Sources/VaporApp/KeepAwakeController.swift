// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import IOKit.pwr_mgt
import Observation

/// Idle-system and optional idle-display assertions for the lifetime of the normal menu bar app.
@MainActor
@Observable
final class KeepAwakeController {
    private let defaults: UserDefaults?
    private let preferenceKey = "keepAwake"
    private let keepUnlockedPreferenceKey = "keepUnlocked"
    private let acquire: () -> IOPMAssertionID?
    private let acquireDisplay: () -> IOPMAssertionID?
    private(set) var isEnabled: Bool
    private(set) var isKeepUnlockedEnabled: Bool
    private(set) var assertionID: IOPMAssertionID?
    private(set) var displayAssertionID: IOPMAssertionID?
    private var running = false

    init(
        defaults: UserDefaults?,
        acquire: @escaping () -> IOPMAssertionID? = requestIdleSystemAssertion,
        acquireDisplay: @escaping () -> IOPMAssertionID? = requestIdleDisplayAssertion
    ) {
        self.defaults = defaults
        self.acquire = acquire
        self.acquireDisplay = acquireDisplay
        isEnabled = defaults?.object(forKey: preferenceKey) as? Bool ?? true
        isKeepUnlockedEnabled = defaults?.object(forKey: keepUnlockedPreferenceKey) as? Bool ?? false
    }

    isolated deinit {
        if let assertionID { IOPMAssertionRelease(assertionID) }
        if let displayAssertionID { IOPMAssertionRelease(displayAssertionID) }
    }

    func start() {
        running = true
        updateAssertion()
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        defaults?.set(enabled, forKey: preferenceKey)
        updateAssertion()
    }

    func setKeepUnlockedEnabled(_ enabled: Bool) {
        isKeepUnlockedEnabled = enabled
        defaults?.set(enabled, forKey: keepUnlockedPreferenceKey)
        updateAssertion()
    }

    func stop() {
        running = false
        updateAssertion()
    }

    var isUnavailable: Bool { running && isEnabled && assertionID == nil }

    var isKeepUnlockedUnavailable: Bool {
        running && isEnabled && isKeepUnlockedEnabled && displayAssertionID == nil
    }

    var help: String {
        if isUnavailable {
            return "macOS could not keep this Mac awake. Turn Keep awake off and on to retry."
        }
        if isKeepUnlockedEnabled {
            return "Keep this Mac awake while Vapor runs."
        }
        return "Keep this Mac awake while Vapor runs. The display can sleep."
    }

    var keepUnlockedHelp: String {
        if isKeepUnlockedUnavailable {
            return "macOS could not keep the display on. Turn Keep unlocked off and on to retry."
        }
        return "Keep the display on while this Mac is idle. Your Mac can lock for other reasons."
    }

    private func updateAssertion() {
        if running && isEnabled {
            if assertionID == nil {
                assertionID = acquire()
            }
        } else if let assertionID {
            IOPMAssertionRelease(assertionID)
            self.assertionID = nil
        }

        if running && isEnabled && isKeepUnlockedEnabled {
            if displayAssertionID == nil {
                displayAssertionID = acquireDisplay()
            }
        } else if let displayAssertionID {
            IOPMAssertionRelease(displayAssertionID)
            self.displayAssertionID = nil
        }
    }
}

private func requestIdleSystemAssertion() -> IOPMAssertionID? {
    var id = IOPMAssertionID(0)
    let result = IOPMAssertionCreateWithName(
        kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
        IOPMAssertionLevel(kIOPMAssertionLevelOn),
        "Vapor Keep awake" as CFString,
        &id)
    return result == kIOReturnSuccess ? id : nil
}

private func requestIdleDisplayAssertion() -> IOPMAssertionID? {
    var id = IOPMAssertionID(0)
    let result = IOPMAssertionCreateWithName(
        kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
        IOPMAssertionLevel(kIOPMAssertionLevelOn),
        "Vapor Keep unlocked" as CFString,
        &id)
    return result == kIOReturnSuccess ? id : nil
}
