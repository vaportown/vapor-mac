// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporMacCore
import XCTest
@testable import VaporApp

final class SetupServiceTests: XCTestCase {
    func testTerminalRecoveryUsesTheMatchingCLIWithoutRelyingOnShellPath() {
        let path = "/Users/Pat's Mac/.local/bin/vapor"
        XCTAssertEqual(SetupService.StartIssue.couldNotStart.terminalCommand(cli: path),
                       "'/Users/Pat'\\''s Mac/.local/bin/vapor' daemon start")
        XCTAssertNil(SetupService.StartIssue.missingCommand.terminalCommand(cli: path))
    }

    @MainActor
    func testSetupDescribesRegistrationAndRepairWithoutOfferingAReplacement() {
        let store = PoolStore(environment: ["VAPOR_DAEMON_URL": DaemonEndpoint.defaultLocal.rawString,
                                            "VAPOR_MAC_LOG_PATH": "/dev/null"], loadCloudToken: { nil })
        let service = store.setupService
        service.phase = .available
        XCTAssertEqual(service.title(hasDaemon: false), "Install the Vapor service")
        service.phase = .registration
        XCTAssertEqual(service.title(hasDaemon: true), "Install the Vapor service")
        service.phase = .existing
        XCTAssertEqual(service.title(hasDaemon: true), "Start the Vapor service")
        XCTAssertEqual(service.title(hasDaemon: false), "Reconnect the Vapor service")
        service.startIssue = .missingCommand
        XCTAssertTrue(service.startIssue?.guidance.contains("Recheck") == true)
        service.refresh(store, rechecking: true)
        XCTAssertNil(service.startIssue)
    }

    @MainActor
    func testOnlyPersonLaunchCanInstallBeforeFilteringTheEnvironment() {
        XCTAssertTrue(SetupService.personLaunch { _ in false })
        XCTAssertTrue(SetupService.canInstallHost { _ in false })
        for override in ["VAPOR_INSTALL_DIR", "VAPOR_TARGET"] {
            XCTAssertTrue(SetupService.personLaunch { $0 == override }, override)
            XCTAssertFalse(SetupService.canInstallHost { $0 == override }, override)
        }
        for marker in ["VAPOR_SESSION_ID", "VAPOR_ACCOUNT_ID", "VAPOR_TASK_ID", "VAPOR_SESSION_TOKEN",
                       "VAPOR_SESSION_CREDENTIAL", "VAPOR_SESSION_LINK_CREDENTIAL", "VAPOR_AUTH_TOKEN",
                       "VAPOR_CLOUD_TOKEN", "VAPOR_HOST_ID", "VAPOR_DAEMON_URL", "VAPOR_MAC_WINDOW_MODE", "VAPOR_MAC_MAIN_WINDOW",
                       "VAPOR_MAC_MAIN_WINDOW_SCRIPT", "VAPOR_MAC_MAIN_WINDOW_SHOT"] {
            XCTAssertFalse(SetupService.personLaunch { $0 == marker }, marker)
            XCTAssertFalse(SetupService.canInstallHost { $0 == marker }, marker)
        }
    }

    @MainActor
    func testAnOverrideEvenAtTheDefaultAddressCannotInstallOrReconnect() {
        let store = PoolStore(environment: ["VAPOR_DAEMON_URL": DaemonEndpoint.defaultLocal.rawString,
                                            "VAPOR_MAC_LOG_PATH": "/dev/null"], loadCloudToken: { nil })
        XCTAssertTrue(store.usesManagedHostEndpoint)
        XCTAssertFalse(SetupService.isLocalTarget(store))
        store.setupService.phase = .available
        store.isBusy = true
        store.setupService.install(store, inTerminal: false)
        XCTAssertEqual(store.setupService.phase, .available)
        store.isBusy = false
        store.setupService.install(store, inTerminal: false)
        XCTAssertEqual(store.setupService.phase, .needsPerson)
        store.setupService.phase = .installing
        store.setupService.refresh(store, rechecking: true)
        XCTAssertEqual(store.setupService.phase, .installing)
    }

    func testExistingCommandsServiceAndIncompleteInstallAllBlockFirstInstall() throws {
        let home = "/Users/fixture"
        XCTAssertTrue(SetupServiceInstaller.isFresh(home: home, missing: { _ in true }))
        let paths = LocalDaemonDiscovery.candidatePaths(homeDirectory: home)
            + LocalVaporCLIDiscovery.candidatePaths(homeDirectory: home)
            + ["\(home)/Library/LaunchAgents/town.vapor.vapord.plist",
               "\(home)/.config/vapor/install.json", "\(home)/.local/share/vapor/current",
               "\(home)/.config/vapor/cloud.json", "\(home)/.config/vapor/pool.json",
               "\(home)/.local/bin/vapor-plugin-host"]
        for path in paths {
            XCTAssertFalse(SetupServiceInstaller.isFresh(home: home) { $0 != path }, path)
        }
        let root = try temporaryDirectory()
        let link = root.appendingPathComponent("vapord")
        XCTAssertTrue(SetupServiceInstaller.isAbsent(link.path))
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "missing")
        XCTAssertFalse(SetupServiceInstaller.isAbsent(link.path))
        let bin = root.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let trail = bin.appendingPathComponent("vapor-trail-0.6.12")
        func fresh() -> Bool {
            SetupServiceInstaller.isFresh(home: root.path) { !$0.hasPrefix(root.path) || SetupServiceInstaller.isAbsent($0) }
        }
        XCTAssertTrue(fresh())
        try FileManager.default.createSymbolicLink(atPath: trail.path, withDestinationPath: "missing")
        XCTAssertFalse(fresh())
    }

    func testRegistrationKeepsInstalledCommandsAndRefusesSavedOrManagedHosts() throws {
        let root = try temporaryDirectory()
        let bin = root.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        func canRegister() -> Bool {
            SetupServiceInstaller.canRegister(home: root.path) { !$0.hasPrefix(root.path) || SetupServiceInstaller.isAbsent($0) }
        }
        for name in ["vapor", "vapord"] {
            XCTAssertFalse(canRegister())
            let command = bin.appendingPathComponent(name)
            try "do not run".write(to: command, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: command.path)
        }
        XCTAssertTrue(canRegister())
        XCTAssertFalse(SetupServiceInstaller.canRegister(home: root.path) { $0 != "/opt/homebrew/bin/vapor" })
        for name in ["Library/LaunchAgents/town.vapor.vapord.plist", "Library/Logs/vapord.log",
                     ".config/vapor/cloud.json", ".config/vapor/pool.json"] {
            XCTAssertFalse(SetupServiceInstaller.canRegister(home: root.path) { $0 != root.path + "/" + name })
        }
        let script = root.appendingPathComponent("service.sh")
        try #"test "$*" = "--host-only --register-service""#.write(to: script, atomically: true, encoding: .utf8)
        XCTAssertTrue(SetupServiceInstaller(script: script, home: root.path).run(registerOnly: true, timeout: 5))
    }

    func testOnlyThePinnedFirstInstallRunsAndTerminalMatchesIt() throws {
        let root = try temporaryDirectory()
        let script = root.appendingPathComponent("install-vapor.sh")
        let installer = SetupServiceInstaller(script: script, home: root.path)
        let env = installer.environment(from: ["DO_NOT_TRACK": "1", "VAPOR_TELEMETRY_DISABLED": "true",
                                              "VAPOR_AUTH_TOKEN": "fixture", "VAPOR_TARGET": "untrusted", "PATH": "/mock"])
        XCTAssertEqual(env, ["HOME": root.path, "CURL_HOME": "/var/empty", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                             "DO_NOT_TRACK": "1", "VAPOR_TELEMETRY_DISABLED": "1"])
        let expected = "--host-only --vapor-version \(LocalDaemonDiscovery.pinnedRelease) --start-new-host"
        XCTAssertTrue(LocalDaemonDiscovery.firstInstallCommand.contains(expected))
        XCTAssertTrue(LocalDaemonDiscovery.installScript().contains(LocalDaemonDiscovery.firstInstallCommand))
        XCTAssertFalse(LocalDaemonDiscovery.installScript(updating: true).contains("--start-new-host"))
        // A private fixture, never the packaged installer. A space and a quote in
        // the path exercise passing arguments without interpolating shell code.
        try """
        set -eu
        test "$#" = 4
        test "$*" = "\(expected)"
        test "$0" = "$HOME/install-vapor.sh"
        test "$PATH" = /usr/bin:/bin:/usr/sbin:/sbin
        test "$CURL_HOME" = /var/empty
        test -z "${VAPOR_INSTALL_DIR+x}${VAPOR_SESSION_ID+x}${VAPOR_TARGET+x}${VAPOR_DAEMON_URL+x}"
        """.write(to: script, atomically: true, encoding: .utf8)
        XCTAssertTrue(installer.run(timeout: 5))
        try "exit 2".write(to: script, atomically: true, encoding: .utf8)
        XCTAssertFalse(installer.run(timeout: 5))
    }

    func testAStalledInstallerIsBounded() throws {
        let root = try temporaryDirectory()
        let script = root.appendingPathComponent("install-vapor.sh")
        try "exec /bin/sleep 30".write(to: script, atomically: true, encoding: .utf8)
        let started = ContinuousClock.now
        XCTAssertFalse(SetupServiceInstaller(script: script, home: root.path).run(timeout: 0.2))
        XCTAssertLessThan(started.duration(to: .now), .seconds(6))
    }

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Vapor's test \(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }
}
