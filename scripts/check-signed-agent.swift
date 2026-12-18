// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Darwin
import Foundation

/// Built with the exact SDK sources used by this app, on the hosted release runner.
/// The client authenticates the live peer. There is no development socket or signing exemption.
@main
enum CheckSignedAgent {
    static func main() async {
        do { try await check() }
        catch {
            FileHandle.standardError.write(Data("Signed local service check failed. \(error)\n".utf8))
            exit(1)
        }
    }

    enum Failure: Error { case wrongRunner, wrongBundle, unexpectedInventory, serviceUnavailable, incompatibleClientAccepted }

    /// Simulate an older SDK. This uses the standard authenticated peer check,
    /// sends no prompt, and cannot invoke the SDK's automatic helper launcher.
    static func rejectIncompatibleClient() throws {
        let socket = try AgentSocket(timeout: .seconds(5))
        try socket.connect(to: .standard)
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
              home.hasPrefix("/private/tmp/vapor-agent."),
              LocalEndpoint.standard.path == home + "/.local/state/vapor/agents.sock"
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
                try rejectIncompatibleClient()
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
