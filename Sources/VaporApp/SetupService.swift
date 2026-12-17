// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Darwin
import Foundation
import Observation
import VaporMacCore

/// Welcome, Settings and recovery share the same first install, even if the
/// person closes one of those views while the service is downloading.
@MainActor @Observable
final class SetupService {
    enum Phase {
        case available, registration, installing, failed, registrationFailed, terminal, existing, needsPerson, unsupported

        var registersService: Bool { self == .registration || self == .registrationFailed }
    }

    var phase = Phase.terminal

    enum StartIssue: Sendable {
        case missingCommand, couldNotStart

        func terminalCommand(cli: String) -> String? {
            guard self == .couldNotStart else { return nil }
            return ProfileLoginPlan.shellSingleQuote(cli) + " daemon start"
        }

        var guidance: String {
            switch self {
            case .missingCommand:
                "Vapor found vapord without the vapor command beside it. Repair both commands with the tool you used to install them, then choose Recheck."
            case .couldNotStart:
                "The service didn’t start. Try again, or start it with the tool you used to install it and choose Recheck."
            }
        }
    }
    var startIssue: StartIssue?

    func title(hasDaemon: Bool) -> String {
        if phase.registersService { return "Install the Vapor service" }
        if hasDaemon { return "Start the Vapor service" }
        if phase == .existing { return "Reconnect the Vapor service" }
        return "Install the Vapor service"
    }

    static func personLaunch(hasVariable: (String) -> Bool = { getenv($0) != nil }) -> Bool {
        do { try CloudHostLinker.requirePerson(hasVariable: hasVariable) } catch { return false }
        return !["VAPOR_DAEMON_URL", "VAPOR_SESSION_CREDENTIAL", "VAPOR_SESSION_LINK_CREDENTIAL",
                 "VAPOR_HOST_ID", "VAPOR_AUTH_TOKEN", "VAPOR_CLOUD_TOKEN", "VAPOR_MAC_WINDOW_MODE", "VAPOR_MAC_MAIN_WINDOW",
                 "VAPOR_MAC_MAIN_WINDOW_SCRIPT", "VAPOR_MAC_MAIN_WINDOW_SHOT"].contains(where: hasVariable)
    }

    // Match the shell installer's refusal before preparing a minimal environment.
    // A custom host destination does not prevent local dictation or provider setup.
    static func canInstallHost(hasVariable: (String) -> Bool = { getenv($0) != nil }) -> Bool {
        personLaunch(hasVariable: hasVariable) && !hasVariable("VAPOR_INSTALL_DIR") && !hasVariable("VAPOR_TARGET")
    }

    static func isLocalTarget(_ store: PoolStore) -> Bool {
        store.allowConnections && store.usesManagedHostEndpoint && store.daemonURLString == DaemonEndpoint.defaultLocal.rawString
            && !store.hasDaemonURLEnvOverride && store.connectionModeOverride == nil
            && !store.useCloudRelay && !store.accountPresentation.subscriptionRequired
    }

    private func inspect(_ store: PoolStore) -> Phase {
        guard Self.isLocalTarget(store), Self.canInstallHost(), getuid() != 0, geteuid() == getuid() else {
            return .needsPerson
        }
        guard !store.isConnected, store.daemonVersion == nil, store.state.hosts.isEmpty else { return .existing }
        let home = NSHomeDirectory()
        let register = store.localDaemonPath == "\(home)/.local/bin/vapord" && SetupServiceInstaller.canRegister(home: home)
        guard register || (store.localDaemonPath == nil && SetupServiceInstaller.isFresh(home: home)) else { return .existing }
        #if arch(arm64)
        guard NotificationManager.isBundledApp else { return register ? .existing : .terminal }
        guard Bundle.main.bundleIdentifier == "town.vapor.mac",
              !LocalDaemonDiscovery.isTranslocatedOrDMG(bundlePath: Bundle.main.bundlePath),
              SetupServiceInstaller.bundled != nil else { return .needsPerson }
        return register ? .registration : .available
        #else
        return .unsupported
        #endif
    }

    func refresh(_ store: PoolStore, rechecking: Bool = false) {
        guard store.allowConnections, phase != .installing else { return }
        let next = inspect(store)
        if rechecking || store.isConnected || store.localDaemonPath == nil || next.registersService { startIssue = nil }
        if !rechecking && ((phase == .failed && next == .available) ||
                          (phase == .registrationFailed && next == .registration)) { return }
        phase = next
    }

    func install(_ store: PoolStore, inTerminal: Bool) {
        guard store.allowConnections, !store.isBusy, !store.isConnected, phase != .installing else { return }
        let register = phase.registersService
        store.refreshLocalDaemonPath()
        refresh(store, rechecking: !inTerminal)
        // Do not turn a request to start the installed pair into a download
        // (or start a pair that appeared between display and the click).
        guard register == phase.registersService else { return }
        if inTerminal {
            guard phase == .terminal || phase == .failed else { return }
            store.installLocalDaemon()
            return
        }
        guard phase == .available || phase == .registration, let installer = SetupServiceInstaller.bundled else { return }
        phase = .installing
        Task {
            let installed = await Task.detached(priority: .utility) { installer.run(registerOnly: register) }.value
            store.refreshLocalDaemonPath()
            let found = store.localDaemonPath != nil
            phase = installed && found ? .existing : (register ? .registrationFailed : .failed)
            guard Self.isLocalTarget(store), !store.isConnected else { return }
            store.retryTransport()
        }
    }
}

/// Use the release pin and the same fresh-host checks as the Terminal action.
/// Do not inherit shell startup files, session markers or install overrides.
struct SetupServiceInstaller: Sendable {
    let script: URL
    let home: String

    static var bundled: Self? {
        var info = stat()
        guard let script = Bundle.main.resourceURL?.appendingPathComponent("install-vapor.sh"),
              lstat(script.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              FileManager.default.isReadableFile(atPath: script.path) else { return nil }
        return Self(script: script, home: NSHomeDirectory())
    }

    private static func servicePaths(home: String) -> [String] {
        ["\(home)/Library/LaunchAgents/town.vapor.vapord.plist", "\(home)/Library/Logs/vapord.log",
         "\(home)/.config/vapor/cloud.json", "\(home)/.config/vapor/pool.json"]
    }

    /// A CLI-only installation can add the missing service without replacing
    /// the commands. The installer verifies the pair and the idle host again.
    static func canRegister(home: String, missing: (String) -> Bool = SetupServiceInstaller.isAbsent) -> Bool {
        let commands = LocalVaporCLIDiscovery.candidatePaths(homeDirectory: home)
        let daemons = LocalDaemonDiscovery.candidatePaths(homeDirectory: home)
        return [commands[0], daemons[0]].allSatisfy(FileManager.default.isExecutableFile(atPath:))
            && commands.dropFirst().allSatisfy(missing) && daemons.dropFirst().allSatisfy(missing)
            && servicePaths(home: home).allSatisfy(missing)
    }

    static func isFresh(home: String, missing: (String) -> Bool = SetupServiceInstaller.isAbsent) -> Bool {
        let paths = LocalDaemonDiscovery.candidatePaths(homeDirectory: home)
            + LocalVaporCLIDiscovery.candidatePaths(homeDirectory: home)
            + servicePaths(home: home)
            + ["\(home)/.config/vapor/install.json", "\(home)/.local/share/vapor/current",
               "\(home)/.local/bin/vapor-plugin-host"]
        guard paths.allSatisfy(missing) else { return false }
        for directory in ["\(home)/.local/share/vapor/versions", "\(home)/.local/bin"] where !missing(directory) {
            var info = stat()
            guard lstat(directory, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  let files = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return false }
            if directory.hasSuffix("/versions") && !files.isEmpty { return false }
            if files.contains(where: { $0 == "vapor-trail" || $0.hasPrefix("vapor-trail-") }) { return false }
        }
        return true
    }

    /// A dangling link or an unreadable directory is still an occupied path.
    static func isAbsent(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) != 0 && errno == ENOENT
    }

    func environment(from parent: [String: String]) -> [String: String] {
        var result = ["HOME": home, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CURL_HOME": "/var/empty"]
        for key in ["DO_NOT_TRACK", "VAPOR_TELEMETRY_DISABLED"] {
            guard let value = parent[key]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !["", "0", "false"].contains(value) else { continue }
            result[key] = "1"
        }
        return result
    }

    func run(registerOnly: Bool = false, timeout: TimeInterval = 300) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [script.path, "--host-only"] + (registerOnly ? ["--register-service"] :
            ["--vapor-version", LocalDaemonDiscovery.pinnedRelease, "--start-new-host"])
        process.environment = environment(from: ProcessInfo.processInfo.environment)
        return SetupCommand.run(process, timeout: timeout)
    }
}

/// A setup command returns only its exit status. Keep its output and the
/// person's current project out of the app, logs, and diagnostic snapshots.
enum SetupCommand {
    static func run(_ process: Process, timeout: TimeInterval) -> Bool {
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() } catch { return false }
        guard finished.wait(timeout: .now() + timeout) == .success else {
            // Only signal our own process group.
            let pid = process.processIdentifier
            if process.isRunning, pid > 1 {
                kill(getpgid(pid) == pid ? -pid : pid, SIGTERM)
                if finished.wait(timeout: .now() + 3) == .timedOut, process.isRunning {
                    kill(getpgid(pid) == pid ? -pid : pid, SIGKILL)
                }
            }
            return false
        }
        return process.terminationReason == .exit && process.terminationStatus == 0
    }
}
