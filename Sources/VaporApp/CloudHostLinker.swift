// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporMacCore

@MainActor
enum CloudHostLinker {
    static func link(token: String, endpoint: DaemonEndpoint) async throws {
        try await sequence(token: token, endpoint: endpoint, unlink: false)
    }

    static func unlink(token: String, endpoint: DaemonEndpoint) async throws {
        try await sequence(token: token, endpoint: endpoint, unlink: true)
    }

    static func runInstalledCLI(arguments: [String], input: Data, endpoint: DaemonEndpoint) async throws -> Data {
        try await run(executable: installedCLI(), arguments: arguments, input: input, endpoint: endpoint)
    }

    private static func installedCLI() throws -> String {
        let candidates = LocalDaemonDiscovery.candidatePaths(homeDirectory: NSHomeDirectory())
            .map { URL(fileURLWithPath: $0).deletingLastPathComponent().appendingPathComponent("vapor").path }
        guard let executable = candidates.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw failure("Install the current Vapor CLI on this Mac.")
        }
        return executable
    }

    private static func sequence(token: String, endpoint: DaemonEndpoint, unlink: Bool) async throws {
        let executable = try installedCLI()
        struct Input: Encodable { let token: String }
        let payload = try JSONEncoder().encode(Input(token: token))
        let data = try await run(executable: executable, arguments: ["cloud", unlink ? "unlink" : "link", "--json-stdin"], input: payload, endpoint: endpoint)
        if unlink {
            struct Result: Decodable { let unlinked: Bool }
            guard try JSONDecoder().decode(Result.self, from: data).unlinked else { return }
        }
        for arguments in [["daemon", "install"], ["daemon", "restart"]] {
            try Task.checkCancellation()
            _ = try await run(executable: executable, arguments: arguments, endpoint: endpoint)
        }
    }

    static func run(executable: String, arguments: [String], input: Data = Data(), endpoint: DaemonEndpoint, timeout: Duration = .seconds(20), onLaunch: ((Int32) -> Void)? = nil) async throws -> Data {
        let command = CloudHostCommand(executable: executable, arguments: arguments, input: input, endpoint: endpoint, onLaunch: onLaunch)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await command.run(timeout: timeout)
        } onCancel: {
            Task { @MainActor in command.cancel() }
        }
    }

    fileprivate static func failure(_ message: String) -> VaporClientError {
        .httpError(statusCode: 0, message: message)
    }
}

/// Owns one child until termination; no subsequent service step starts after cancellation.
@MainActor
private final class CloudHostCommand {
    private let process = Process()
    private let stdin = Pipe()
    private let stdout = Pipe()
    private let input: Data
    private let onLaunch: ((Int32) -> Void)?
    private var continuation: CheckedContinuation<Data, any Error>?
    private var timer: Task<Void, Never>?
    private var stopped: (any Error)?

    init(executable: String, arguments: [String], input: Data, endpoint: DaemonEndpoint, onLaunch: ((Int32) -> Void)?) {
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["VAPOR_DAEMON_URL"] = endpoint.rawString
        process.environment = environment
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        self.input = input
        self.onLaunch = onLaunch
    }

    func run(timeout: Duration) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            if let stopped { finish(.failure(stopped)); return }
            process.terminationHandler = { [weak self] process in
                let status = process.terminationStatus
                Task { @MainActor [weak self] in self?.terminated(status: status) }
            }
            do {
                try process.run()
                onLaunch?(process.processIdentifier)
                try stdin.fileHandleForWriting.write(contentsOf: input)
                try stdin.fileHandleForWriting.close()
                timer = Task { [weak self] in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    self?.stop(CloudHostLinker.failure("Connecting this Mac timed out. Try again."))
                }
            } catch { finish(.failure(error)) }
        }
    }

    func cancel() { stop(CancellationError()) }

    private func stop(_ error: any Error) {
        stopped = error
        if process.isRunning { process.terminate() }
        else if continuation != nil { finish(.failure(error)) }
    }

    private func terminated(status: Int32) {
        if let stopped { finish(.failure(stopped)); return }
        guard status == 0 else {
            finish(.failure(CloudHostLinker.failure("Could not connect this Mac. Update the Vapor CLI and try again.")))
            return
        }
        finish(.success(stdout.fileHandleForReading.readDataToEndOfFile()))
    }

    private func finish(_ result: Result<Data, any Error>) {
        guard let continuation else { return }
        self.continuation = nil
        timer?.cancel()
        timer = nil
        continuation.resume(with: result)
    }
}
