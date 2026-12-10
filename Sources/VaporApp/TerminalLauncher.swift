// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Foundation
import VaporMacCore

/// Launches one-shot flows in Terminal.app via self-deleting `.command` files.
/// Uses zero AppleScript and triggers zero Automation/TCC prompts.
enum TerminalLauncher {
    static func launch(plan: ProfileLoginPlan) throws {
        let fm = FileManager.default
        let dirURL = URL(fileURLWithPath: plan.profileDir, isDirectory: true)
        try fm.createDirectory(
            at: dirURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: plan.profileDir)

        try launchScript(plan.scriptContents, prefix: "vapor-login-\(plan.provider.rawValue)-\(plan.slug)")
    }

    static func launchScript(_ script: String, prefix: String) throws {
        let fm = FileManager.default
        let scriptName = "\(prefix)-\(UUID().uuidString.prefix(8)).command"
        let scriptURL = fm.temporaryDirectory.appendingPathComponent(scriptName)
        guard let data = script.data(using: .utf8) else {
            throw CocoaError(.fileWriteInapplicableStringEncoding)
        }
        try data.write(to: scriptURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)

        let terminalURL = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        if fm.fileExists(atPath: terminalURL.path) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.open([scriptURL], withApplicationAt: terminalURL, configuration: config)
            return
        }

        guard NSWorkspace.shared.open(scriptURL) else {
            throw NSError(
                domain: "TerminalLauncher",
                code: 1,
                userInfo: [
                    NSLocalizedDescriptionKey: "Failed to open script in Terminal (\(scriptURL.lastPathComponent))."
                ]
            )
        }
    }
}
