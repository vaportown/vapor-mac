// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import AppKit
import Foundation
import VaporMacCore

/// Puts Rex in front of the person. The store is given one, so a test or a render gives
/// its own and nothing it does reaches the Rex that is running.
struct RexPresenter: Sendable {
    typealias IsCurrent = @MainActor @Sendable () -> Bool
    /// Lets Rex make itself the active app, which macOS allows only when the active app
    /// agrees. Called before the daemon asks Rex to show a session.
    var yieldActivation: @MainActor @Sendable () -> Void
    /// Runs `script` when there is one, then brings Rex forward. Returns the script's
    /// AppleScript error number, or `nil` when it ran or there was none to run.
    var present: @MainActor @Sendable (_ script: String?, _ isCurrent: IsCurrent) async -> Int?

    static let live = RexPresenter(
        yieldActivation: {
            guard let app = NSApp, app.isActive, let rex = runningRex() else { return }
            app.yieldActivation(to: rex)
        },
        present: { script, isCurrent in
            guard isCurrent() else { return nil }
            var errorCode: Int?
            if let script {
                // AppleScript waits on Rex, and on a person the first time macOS asks
                // whether Vapor may control it.
                errorCode = await Task.detached(priority: .userInitiated) {
                    var errorInfo: NSDictionary?
                    NSAppleScript(source: script)?.executeAndReturnError(&errorInfo)
                    return errorInfo?[NSAppleScript.errorNumber] as? Int
                }.value
            }
            if isCurrent() { bringForward() }
            return errorCode
        }
    )

    private static func runningRex() -> NSRunningApplication? {
        NSWorkspace.shared.runningApplications.first {
            $0.bundleIdentifier == RexDistribution.bundleIdentifier || $0.localizedName == "Rex"
        }
    }

    /// Opening the app is the one way to the front that macOS grants an app that is not
    /// active itself, and it reopens a window when Rex has none.
    @MainActor
    private static func bringForward() {
        let installed = NSWorkspace.shared.urlForApplication(withBundleIdentifier: RexDistribution.bundleIdentifier)
            ?? {
                let fallback = URL(fileURLWithPath: RexDistribution.applicationPath)
                return FileManager.default.fileExists(atPath: fallback.path) ? fallback : nil
            }()
        if let installed {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(at: installed, configuration: config)
        } else {
            runningRex()?.activate(options: [.activateAllWindows])
        }
    }
}
#endif
