// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
#if canImport(Security)
import Security
#endif

/// Only the release-signed apps send telemetry: debug builds, tests, simulators, local
/// bundles, and forks signed by anyone else never do (C1).
public enum OfficialBuild {
    public static let teamIdentifier = "8AAP53VTW3"
    public static let macBundleIdentifier = "town.vapor.mac"
    public static let iosBundleIdentifier = "town.vapor.ios"
    /// Set in Info.plist only by the release workflows: the Mac release's bundling step
    /// (`<true/>`) and the iOS TestFlight archive (`YES`).
    public static let infoPlistMarker = "VaporOfficialBuild"

    static func isMarked(_ value: Any?) -> Bool {
        (value as? Bool) == true || (value as? String) == "YES"
    }

    public static var isOfficial: Bool {
        #if DEBUG
        return false
        #else
        let environment = ProcessInfo.processInfo.environment
        guard environment["XCTestConfigurationFilePath"] == nil, environment["XCTestBundlePath"] == nil,
              NSClassFromString("XCTestCase") == nil else { return false }
        #if os(macOS)
        guard Bundle.main.bundleIdentifier == macBundleIdentifier,
              isMarked(Bundle.main.object(forInfoDictionaryKey: infoPlistMarker)) else { return false }
        return isSignedByVaporDeveloperID()
        #elseif os(iOS) && !targetEnvironment(simulator)
        guard Bundle.main.bundleIdentifier == iosBundleIdentifier,
              isMarked(Bundle.main.object(forInfoDictionaryKey: infoPlistMarker)) else { return false }
        return keychainTeamPrefix() == teamIdentifier
        #else
        return false
        #endif
        #endif
    }

    #if os(macOS)
    /// The running code is valid and signed with Vapor's Developer ID Application certificate.
    static func isSignedByVaporDeveloperID() -> Bool {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return false }
        let text = """
        anchor apple generic and identifier "\(macBundleIdentifier)" \
        and certificate 1[field.1.2.840.113635.100.6.2.6] exists \
        and certificate leaf[field.1.2.840.113635.100.6.1.13] exists \
        and certificate leaf[subject.OU] = "\(teamIdentifier)"
        """
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }
    #endif

    #if os(iOS)
    /// The app identifier prefix the system gave this app's keychain items. For an App Store
    /// or TestFlight build of Vapor for iOS it is the team identifier.
    static func keychainTeamPrefix() -> String? {
        let service = "town.vapor.telemetry.build-check"
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service,
                                   kSecAttrAccount as String: "probe"]
        var query = base
        query[kSecReturnAttributes as String] = true
        var item: CFTypeRef?
        var status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            var add = base
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            add[kSecValueData as String] = Data()
            add[kSecReturnAttributes as String] = true
            status = SecItemAdd(add as CFDictionary, &item)
        }
        guard status == errSecSuccess, let attributes = item as? [String: Any],
              let group = attributes[kSecAttrAccessGroup as String] as? String,
              let prefix = group.split(separator: ".").first else { return nil }
        return String(prefix)
    }
    #endif
}
