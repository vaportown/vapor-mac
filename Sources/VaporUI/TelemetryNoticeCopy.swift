// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

/// Words for the telemetry notice and setting, shared by Vapor for Mac and Vapor for iOS.
/// Not called anonymous: while signed in, reports carry the vapor.town account id.
public enum TelemetryNoticeCopy {
    public static let toggle = "Share usage counts and crash reports"
    public static let notice = "Vapor sends usage counts and crash reports to vapor.town to find bugs. When you are signed in, they are linked to your vapor.town account id. It never sends prompts, terminal output, file paths, or your e-mail address. Change this in Settings."
    public static let detail = "Counts of app launches, updates, and features used, and crash reports with personal data removed. When you are signed in, they are linked to your vapor.town account id. Never prompts, terminal output, file paths, or your e-mail address."
    public static let overridden = "Turned off on this Mac by an environment variable, a managed setting, or a development build."
    public static let promptTitle = "Help improve Vapor"
    public static let promptBody = "Share usage counts and crash reports with vapor.town. When you are signed in, they are linked to your vapor.town account id. Vapor never sends prompts, terminal output, file paths, or your e-mail address. You can change this in Settings."
}
