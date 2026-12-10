// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

// The code-signing requirements each end of the speech service's connection sets on the other.
// The system checks them for the sender of every message (`xpc_connection_set_peer_code_signing_requirement`,
// macOS 12, at the app's macOS 14 floor); no code here reads a peer's process id or audit token.
//
// Release builds require Vapor's Developer ID: Apple's anchor, the Developer ID intermediate
// and leaf markers, the team, and the other end's signing identifier. Debug builds are signed
// ad hoc and require the identifier alone; those strings are compiled only under `DEBUG`, and
// scripts/check-speech-service-bundle.py refuses a Developer ID signed bundle whose binaries
// hold their marker, `/* debug build, signed ad hoc */`.

public enum SpeechServiceRequirement {
    public static let team = "8AAP53VTW3"
    public static let appIdentifier = "town.vapor.mac"
    public static let serviceIdentifier = "town.vapor.mac.speech"

    /// What the service requires of the app in a Developer ID build.
    public static let appDeveloperID = "anchor apple generic and identifier \"town.vapor.mac\" and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"8AAP53VTW3\""
    /// What the app requires of the service in a Developer ID build.
    public static let serviceDeveloperID = "anchor apple generic and identifier \"town.vapor.mac.speech\" and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"8AAP53VTW3\""

    #if DEBUG
    /// Debug builds only: the app's identifier, for an ad hoc signature.
    public static let appDebug = "identifier \"town.vapor.mac\" /* debug build, signed ad hoc */"
    /// Debug builds only: the service's identifier, for an ad hoc signature.
    public static let serviceDebug = "identifier \"town.vapor.mac.speech\" /* debug build, signed ad hoc */"
    #endif

    /// What the service requires of the app in this build.
    public static var app: String {
        #if DEBUG
        appDebug
        #else
        appDeveloperID
        #endif
    }

    /// What the app requires of the service in this build.
    public static var service: String {
        #if DEBUG
        serviceDebug
        #else
        serviceDeveloperID
        #endif
    }
}
