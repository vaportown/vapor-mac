// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import CoreText
import os
@_exported import VaporUI

// MARK: - macOS OpenMono Nerd Font Registration

enum VaporFonts {
    private static let registered = OSAllocatedUnfairLock(initialState: false)

    /// Registers bundled `OpenMonoNerd-Regular.ttf` and `OpenMonoNerd-Bold.ttf` via CoreText.
    /// Safe to call multiple times; searches `.app` bundle resources and SwiftPM resource bundles.
    static func register() {
        registered.withLock { didRegister in
            if didRegister { return }
            didRegister = true

            var candidateDirs: [URL] = []
            if let resourceURL = Bundle.main.resourceURL {
                candidateDirs.append(resourceURL.appendingPathComponent("Fonts", isDirectory: true))
                let resSwiftPM = resourceURL.appendingPathComponent("VaporMac_VaporApp.bundle", isDirectory: true)
                candidateDirs.append(resSwiftPM.appendingPathComponent("Fonts", isDirectory: true))
                candidateDirs.append(resSwiftPM.appendingPathComponent("Contents/Resources/Fonts", isDirectory: true))
                candidateDirs.append(resSwiftPM)
            }
            if let execDir = Bundle.main.executableURL?.deletingLastPathComponent() {
                let devSwiftPM = execDir.appendingPathComponent("VaporMac_VaporApp.bundle", isDirectory: true)
                candidateDirs.append(devSwiftPM.appendingPathComponent("Fonts", isDirectory: true))
                candidateDirs.append(devSwiftPM.appendingPathComponent("Contents/Resources/Fonts", isDirectory: true))
                candidateDirs.append(devSwiftPM)
            }

            let fm = FileManager.default
            var seenPaths = Set<String>()
            for dir in candidateDirs {
                guard let entries = try? fm.contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: nil,
                    options: [.skipsHiddenFiles]
                ) else {
                    continue
                }
                for url in entries where url.pathExtension.lowercased() == "ttf" {
                    let standardized = url.standardizedFileURL.path
                    guard seenPaths.insert(standardized).inserted else { continue }
                    CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
                }
            }

            let hasRegular = NSFont(name: VaporFontRegistry.regularPostScriptName, size: 12) != nil
            let hasBold = NSFont(name: VaporFontRegistry.boldPostScriptName, size: 12) != nil
            VaporFontRegistry.setAvailable(regular: hasRegular, bold: hasBold)
        }
    }
}
