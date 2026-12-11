// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
import VaporMacCore
@testable import VaporApp

@MainActor
final class PassivePluginRepairTests: XCTestCase {
    func testLocalLaunchRepairRewritesTheWatchedManifestInPlace() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let bundle = root.appendingPathComponent("Vapor.app", isDirectory: true)
        let executable = bundle.appendingPathComponent("Contents/Helpers/VaporBrowser.app/Contents/MacOS/vapor-browser")
        try fm.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try Data().write(to: executable)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let manifest = URL(fileURLWithPath: LocalPluginDiscovery.browserManifestPath(homeDir: root.path))
        try fm.createDirectory(at: manifest.deletingLastPathComponent(), withIntermediateDirectories: true)
        let old = LocalPluginDiscovery.renderBrowserManifest(executablePath: root.appendingPathComponent("removed").path)
        try old.write(to: manifest, atomically: true, encoding: .utf8)
        let store = PoolStore(environment: ["VAPOR_DAEMON_URL": "http://127.0.0.1:7845", "VAPOR_MAC_LOG_PATH": "/dev/null"],
                              allowConnections: false, connectionModeOverride: .local(.defaultLocal))

        XCTAssertTrue(store.ensureBuiltInPluginsConfigured(homeDir: root.path, bundlePath: bundle.path))
        XCTAssertEqual(try String(contentsOf: manifest, encoding: .utf8),
                       LocalPluginDiscovery.renderBrowserManifest(executablePath: executable.path))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: root.appendingPathComponent(".local/bin/vapor-browser").path),
                       executable.path)
        XCTAssertFalse(store.ensureBuiltInPluginsConfigured(homeDir: root.path, bundlePath: bundle.path))
    }
}
