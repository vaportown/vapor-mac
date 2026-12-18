// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Darwin
import Foundation

/// Built with the exact SDK sources used by this app, on the hosted release runner.
/// The client authenticates the live peer. There is no development socket or signing exemption.
@main
enum CheckSignedAgent {
    static func main() async {
        // Pull requests can verify the path guard without access to signing,
        // AppKit, the helper, or any socket.
        if CommandLine.arguments.dropFirst().elementsEqual(["--check-home"]) {
            guard let home = getenv("CFFIXED_USER_HOME").map({ String(cString: $0) }),
                  isolatedHome(home) else { exit(1) }
            print("Verified a private home for the local service check.")
            return
        }
        do { try await check() }
        catch {
            FileHandle.standardError.write(Data("Signed local service check failed. \(error)\n".utf8))
            exit(1)
        }
    }

    enum Failure: Error { case wrongRunner, wrongBundle, unexpectedInventory, serviceUnavailable, incompatibleClientAccepted }

    /// Foundation can spell /private/tmp as /tmp. Require the same private
    /// directory and a fresh socket location before launching anything.
    static func isolatedHome(_ path: String) -> Bool {
        let requested = URL(fileURLWithPath: path, isDirectory: true)
        let actual = FileManager.default.homeDirectoryForCurrentUser
        var expected = stat()
        var resolved = stat()
        var existing = stat()
        guard path.hasPrefix("/private/tmp/vapor-agent."),
              requested.deletingLastPathComponent().path == "/private/tmp",
              requested.resolvingSymlinksInPath().path == actual.resolvingSymlinksInPath().path,
              lstat(path, &expected) == 0, expected.st_mode & S_IFMT == S_IFDIR,
              expected.st_uid == getuid(), expected.st_mode & 0o077 == 0,
              lstat(actual.path, &resolved) == 0, resolved.st_mode & S_IFMT == S_IFDIR,
              expected.st_dev == resolved.st_dev, expected.st_ino == resolved.st_ino,
              LocalEndpoint.standard.path == actual.path + "/.local/state/vapor/agents.sock",
              lstat(path + "/.local", &existing) != 0, errno == ENOENT
        else { return false }
        return true
    }

    /// Simulate an older SDK. This uses the standard authenticated peer check,
    /// sends no prompt, and cannot invoke the SDK's automatic helper launcher.
    static func rejectIncompatibleClient(expectedPID: pid_t) throws {
        let socket = try AgentSocket(timeout: .seconds(5))
        try socket.connect(to: .standard)
        var peer: pid_t = 0
        var length = socklen_t(MemoryLayout.size(ofValue: peer))
        guard getsockopt(socket.fd, SOL_LOCAL, LOCAL_PEERPID, &peer, &length) == 0,
              length == MemoryLayout<pid_t>.size, peer == expectedPID else { throw Failure.serviceUnavailable }
        try socket.write(AgentWireRequest(version: AgentClient.protocolVersion - 1, prompt: nil))
        let reply: AgentWireReply = try socket.read(within: .seconds(5))
        guard case .failed(.vaporUnavailable) = reply else { throw Failure.incompatibleClientAccepted }
    }

    static func check() async throws {
        try AgentLaunchContext.requirePerson()
        guard CommandLine.arguments.count == 2,
              getenv("GITHUB_ACTIONS").map({ String(cString: $0) }) == "true",
              getenv("GITHUB_REPOSITORY").map({ String(cString: $0) }) == "vaportown/vapor-mac",
              getenv("VAPOR_OFFICIAL_BUILD").map({ String(cString: $0) }) == "1",
              let home = getenv("CFFIXED_USER_HOME").map({ String(cString: $0) }),
              isolatedHome(home)
        else { throw Failure.wrongRunner }

        // Start only the candidate we just signed. Do not install it, open AppKit,
        // inherit the signing environment, download weights or send a prompt.
        let app = URL(fileURLWithPath: CommandLine.arguments[1]).absoluteURL
        guard let bundle = Bundle(url: app), bundle.bundleIdentifier == "town.vapor.mac",
              bundle.object(forInfoDictionaryKey: "VaporOfficialBuild") as? Bool == true,
              bundle.object(forInfoDictionaryKey: "VaporAgentsProtocolVersion") as? Int == AgentClient.protocolVersion
        else { throw Failure.wrongBundle }

        let service = Process()
        service.executableURL = app.appendingPathComponent("Contents/MacOS/Vapor")
        service.currentDirectoryURL = URL(fileURLWithPath: "/")
        service.arguments = ["--serve-local-agent"]
        service.environment = ["HOME": home, "CFFIXED_USER_HOME": home, "TMPDIR": home,
                               "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        service.standardInput = FileHandle.nullDevice
        try service.run()
        defer { if service.isRunning { service.terminate() } }

        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        let client = AgentClient()
        while service.isRunning, ContinuousClock.now < deadline {
            do {
                let status = try await client.localStatus()
                guard service.isRunning else { throw Failure.serviceUnavailable }
                #if arch(arm64)
                let supported = (Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824).rounded() >= 8
                #else
                let supported = false
                #endif
                if supported {
                    guard status.state == .available || status.state == .insufficientSpace,
                          status.modelID == "gemma-4-e2b",
                          status.bytes == 3_583_086_498 else { throw Failure.unexpectedInventory }
                } else {
                    guard status.state == .unsupported else { throw Failure.unexpectedInventory }
                }
                try rejectIncompatibleClient(expectedPID: service.processIdentifier)
                guard try await client.localStatus() == status, service.isRunning else {
                    throw Failure.unexpectedInventory
                }
                print("Rejected an incompatible local client and verified a fresh connection.")
                print("Verified the signed local service and its offline inventory.")
                return
            } catch AgentError.vaporUnavailable {
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        throw Failure.serviceUnavailable
    }
}
