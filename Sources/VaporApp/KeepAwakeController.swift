// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import IOKit.pwr_mgt
import Observation

/// One idle-system assertion for the lifetime of the normal menu bar app.
@MainActor
@Observable
final class KeepAwakeController {
    private let defaults: UserDefaults?
    private let preferenceKey = "keepAwake"
    private let acquire: () -> IOPMAssertionID?
    private(set) var isEnabled: Bool
    private(set) var assertionID: IOPMAssertionID?
    private var running = false

    init(defaults: UserDefaults?, acquire: @escaping () -> IOPMAssertionID? = requestIdleSystemAssertion) {
        self.defaults = defaults
        self.acquire = acquire
        isEnabled = defaults?.object(forKey: preferenceKey) as? Bool ?? true
    }

    isolated deinit {
        if let assertionID { IOPMAssertionRelease(assertionID) }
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

    func stop() {
        running = false
        updateAssertion()
    }

    var isUnavailable: Bool { running && isEnabled && assertionID == nil }

    var help: String {
        if isUnavailable {
            return "macOS could not keep this Mac awake. Turn Keep awake off and on to retry."
        }
        return "Keep this Mac awake while Vapor runs. The display can sleep."
    }

    private func updateAssertion() {
        if running && isEnabled {
            guard assertionID == nil else { return }
            assertionID = acquire()
        } else if let assertionID {
            IOPMAssertionRelease(assertionID)
            self.assertionID = nil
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
