// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Darwin
import Foundation
import VaporMacCore
import VaporUI

@MainActor
enum CloudHostLinker {
    static func link(token: String, endpoint: DaemonEndpoint) async throws {
        try await sequence(token: token, endpoint: endpoint, unlink: false)
    }

    static func unlink(token: String, endpoint: DaemonEndpoint) async throws {
        try await sequence(token: token, endpoint: endpoint, unlink: true)
    }

    static func runInstalledCLI(arguments: [String], input: Data, endpoint: DaemonEndpoint) async throws -> Data {
        try await runInstalledCLI(arguments: arguments, input: input, endpoint: endpoint, timeout: .seconds(20))
    }

    // The receipt command has no request body. Pin its host query just as
    // strictly as the host in a Keep or Prompt body.
    static func runSessionMission(host: String, arguments: [String], input: Data) async throws -> Data {
        try requirePerson()
        guard CompletionScope.identifier(host) else { throw failure("Select this Mac again.") }
        return try await run(executable: installedCLI(), arguments: arguments, input: input,
                             endpoint: .defaultLocal, host: host)
    }

    static func commandEnvironment(_ inherited: [String: String], endpoint: DaemonEndpoint,
                                   host: String?) -> [String: String] {
        var environment = inherited
        environment["VAPOR_DAEMON_URL"] = endpoint.rawString
        if let host { environment["VAPOR_HOST_ID"] = host }
        return environment
    }

    static func queryPromptHistory(_ request: ComposerHistoryRequest) async throws -> ComposerHistoryPage {
        let response = try await run(executable: installedCLI(), arguments: ["history", "prompts", "--query-stdin"],
                                     input: JSONEncoder().encode(request), endpoint: .defaultLocal,
                                     timeout: request.hybrid == true ? .seconds(75) : .seconds(20))
        return try request.decodePage(response)
    }

    // The importer bounds every child read. Let its authorized batches settle when Settings closes.
    static func importPromptHistory(_ window: PromptHistoryImport.Window, apply: Bool, client: VaporClient) async throws -> Data {
        guard client.mode == .local(.defaultLocal) else { throw failure("Choose this Mac to import prompt history.") }
        let hosts = try await client.fetchHosts()
        guard hosts.count == 1, hosts.first?.hostId == window.host else { throw failure("The selected Mac changed.") }
        return try await run(executable: installedCLI(), arguments: window.arguments(apply: apply),
                      endpoint: .defaultLocal, timeout: nil)
    }

    /// Loading the local model can take longer than an ordinary CLI lookup.
    static func prepareHistoryBatch() async throws -> ComposerSearchPreparation {
        let response = try await run(executable: installedCLI(), arguments: ["history", "embed", "--next-batch"],
                                     endpoint: .defaultLocal, timeout: .seconds(75))
        return try ComposerSearchPreparation(response: response)
    }

    /// Only lookup and launch failures prove that the CLI never received the prompt.
    struct ModelCLIUnavailable: LocalizedError {
        var errorDescription: String? {
            "Vapor couldn’t start the local CLI. Install or update the Vapor CLI on this Mac and retry."
        }
    }

    static func runModelCLI(arguments: [String], input: Data, endpoint: DaemonEndpoint) async throws -> Data {
        try requirePerson()
        guard let executable = try? installedCLI() else { throw ModelCLIUnavailable() }
        var arguments = arguments
        if arguments.last == "--person-prompt" {
            // The installed CLI and the running daemon update independently.
            // Probe with no input before the single real launch.
            let help = try? await run(executable: executable, arguments: ["dispatch", "--help"],
                                      endpoint: endpoint, timeout: .seconds(3))
            try Task.checkCancellation()
            if help.map({ String(decoding: $0, as: UTF8.self).contains("--person-prompt") }) != true {
                arguments.removeLast()
            }
        }
        // The command waits up to 60 seconds for its receipt.
        return try await run(executable: executable, arguments: arguments, input: input, endpoint: endpoint,
                             timeout: .seconds(65), modelDispatch: true)
    }

    // Match the CLI's local actor boundary even on versions without structured refusals.
    // A background app started by a session can inherit its markers. Never remove them.
    static func requirePerson(hasVariable: (String) -> Bool = { getenv($0) != nil }) throws {
        if ["VAPOR_SESSION_ID", "VAPOR_ACCOUNT_ID", "VAPOR_TASK_ID", "VAPOR_SESSION_TOKEN",
            "VAPOR_SESSION_CREDENTIAL", "VAPOR_SESSION_LINK_CREDENTIAL"].contains(where: hasVariable) {
            throw NativeModelDispatch.StartError.insideSession
        }
    }

    static func runInstalledCLI(arguments: [String], input: Data, endpoint: DaemonEndpoint,
                                timeout: Duration) async throws -> Data {
        try await run(executable: installedCLI(), arguments: arguments, input: input, endpoint: endpoint, timeout: timeout)
    }

    nonisolated static func installedCLI() throws -> String {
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

    static func run(executable: String, arguments: [String], input: Data = Data(), endpoint: DaemonEndpoint, host: String? = nil, timeout: Duration? = .seconds(20), modelDispatch: Bool = false, onLaunch: ((Int32) -> Void)? = nil) async throws -> Data {
        let command = CloudHostCommand(executable: executable, arguments: arguments, input: input, endpoint: endpoint, host: host, modelDispatch: modelDispatch, onLaunch: onLaunch)
        return try await perform(command, timeout: timeout)
    }

    // The reviewed project is a working directory, never a shell argument.
    // There is no input channel for a draft, credential or tool approval.
    static func runOpenCode(executable: String, command: OpenCodeTerminal.Command) async throws -> Data {
        let child = CloudHostCommand(executable: executable, arguments: command.arguments, input: Data(),
                                     endpoint: .defaultLocal, host: nil, modelDispatch: false, onLaunch: nil,
                                     openCode: command)
        return try await perform(child, timeout: command.project == nil ? .seconds(4) : .seconds(18))
    }

    private static func perform(_ command: CloudHostCommand, timeout: Duration?) async throws -> Data {
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await command.run(timeout: timeout)
        } onCancel: {
            Task { @MainActor in command.cancel() }
        }
    }

    nonisolated fileprivate static func failure(_ message: String) -> VaporClientError {
        .httpError(statusCode: 0, message: message)
    }
}

/// Each local reader or reviewed OpenCode command gets its own launch queue.
/// A filesystem wait must not stall the UI. A stop must serialize with its start.
actor LocalCLIProcess {
    private nonisolated let queue: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    private let process: Process
    private var cancelled = false

    init?(_ process: Process, endpoint: DaemonEndpoint, host: String?, modelDispatch: Bool) {
        guard !modelDispatch, host == nil, endpoint == .defaultLocal,
              process.arguments == ["history", "chapters", "--query-stdin"] ||
              process.arguments == ["history", "session-summaries", "--query-stdin"] else { return nil }
        self.process = process
        queue = DispatchSerialQueue(label: "town.vapor.mac.history-read", qos: .userInitiated)
    }

    fileprivate init(_ process: Process, openCode: OpenCodeTerminal.Command) {
        self.process = process
        process.arguments = openCode.arguments
        process.currentDirectoryURL = openCode.project?.url
        queue = DispatchSerialQueue(label: "town.vapor.mac.opencode", qos: .userInitiated)
    }

    func start() throws -> Int32 {
        guard !cancelled else { throw CancellationError() }
        try process.run()
        return process.processIdentifier
    }

    func stop() {
        cancelled = true
        if process.isRunning { process.terminate() }
    }
}

/// Owns one child until termination; no subsequent service step starts after cancellation.
@MainActor
private final class CloudHostCommand {
    private static let standardLimit = 4 * 1024 * 1024
    private let process = Process()
    private let launcher: LocalCLIProcess?
    private let openCode: OpenCodeTerminal.Command?
    private let stdin = Pipe()
    private let stdout = Pipe()
    private let input: Data
    private let modelDispatch: Bool
    private var writer: DispatchIO?
    private let onLaunch: ((Int32) -> Void)?
    private var continuation: CheckedContinuation<Data, any Error>?
    private var timer: Task<Void, Never>?
    private var stopped: (any Error)?
    private var drain: CLIOutputDrain?
    private var exitStatus: Int32?
    private var output: Data?

    init(executable: String, arguments: [String], input: Data, endpoint: DaemonEndpoint, host: String?,
         modelDispatch: Bool, onLaunch: ((Int32) -> Void)?, openCode: OpenCodeTerminal.Command? = nil) {
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        var environment = CloudHostLinker.commandEnvironment(ProcessInfo.processInfo.environment, endpoint: endpoint, host: host)
        if let openCode {
            // This is a precondition, never an access grant. A replacement
            // between folder review and chdir must not receive the terminal.
            // Remove any inherited value for help, which has no project.
            environment["VAPOR_OPENCODE_PROJECT_ID"] = openCode.project?.identity
        }
        process.environment = environment
        if openCode == nil { process.standardInput = stdin }
        else { process.standardInput = FileHandle.nullDevice }
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        self.openCode = openCode
        if let openCode { launcher = LocalCLIProcess(process, openCode: openCode) }
        else { launcher = LocalCLIProcess(process, endpoint: endpoint, host: host, modelDispatch: modelDispatch) }
        self.modelDispatch = modelDispatch
        self.input = input
        self.onLaunch = onLaunch
    }

    func run(timeout: Duration?) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            if let stopped { finish(.failure(stopped)); return }
            process.terminationHandler = { [weak self] process in
                let status = process.terminationStatus
                Task { @MainActor [weak self] in self?.terminated(status: status) }
            }
            if let launcher {
                // The timeout includes the launch. An exit can arrive before
                // start returns. We still need both its status and the pipe EOF.
                scheduleTimeout(timeout)
                Task {
                    if let stopped { finish(.failure(stopped)); return }
                    do {
                        let pid = try await launcher.start()
                        if stopped == nil { attach(pid, limit: openCode == nil ? Self.standardLimit : 16 * 1024) }
                    } catch {
                        finish(.failure(stopped ?? error))
                    }
                }
                return
            }
            do {
                try process.run()
                // Only files cat may return a full Music take including its effects tail.
                // History attachments carry 12 MiB as base64 plus a receipt.
                let args = process.arguments ?? []
                let file = args.count == 3 && args.starts(with: ["files", "cat"]) && PanelFile.validID(args[2])
                let attachment = args == ["history", "attachment", "--query-stdin"]
                let note = args == ["notes", "save", "--json-stdin"] || args == ["notes", "read", "--json-stdin"]
                let limit = if file { MusicTake.audioLimit }
                    else if note { MeetingNote.envelopeLimit }
                    else if args == ["mission", "edit", "--json-stdin"] { MissionEdit.responseLimit + 1 }
                    else { attachment ? 17 * 1024 * 1024 : Self.standardLimit }
                attach(process.processIdentifier, limit: limit)
                scheduleTimeout(timeout)
            } catch {
                stop(modelDispatch ? CloudHostLinker.ModelCLIUnavailable() : error)
            }
        }
    }

    private func attach(_ pid: Int32, limit: Int) {
        let drain = CLIOutputDrain(handle: stdout.fileHandleForReading, limit: limit)
        self.drain = drain
        drain.start { [weak self] result in
            Task { @MainActor in self?.received(result) }
        }
        onLaunch?(pid)
        if openCode == nil { writer = Self.writeInput(input, to: stdin.fileHandleForWriting) }
    }

    private func scheduleTimeout(_ timeout: Duration?) {
        guard let timeout else { return }
        timer = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            guard let self else { return }
            if modelDispatch { stop(VaporClientError.requestTimedOut(.localDaemon)) }
            else { stop(URLError(.timedOut)) }
        }
    }

    private nonisolated static func writeInput(_ input: Data, to handle: FileHandle) -> DispatchIO {
        let queue = DispatchQueue(label: "town.vapor.mac.cli-input")
        _ = fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1)
        let channel = DispatchIO(type: .stream, fileDescriptor: handle.fileDescriptor, queue: queue) { _ in try? handle.close() }
        let data = input.withUnsafeBytes { DispatchData(bytes: $0) }
        channel.write(offset: 0, data: data, queue: queue) { done, _, _ in
            // An older CLI may reject the flags before reading stdin. Its exit and
            // structured response determine the result even after a broken pipe.
            if done { channel.close() }
        }
        return channel
    }

    func cancel() { stop(CancellationError()) }

    private func stop(_ error: any Error) {
        guard stopped == nil else { return }
        stopped = error
        writer?.close(flags: .stop)
        drain?.cancel()
        if let launcher {
            if exitStatus != nil { finish(.failure(error)) }
            else {
                Task { await launcher.stop() }
                // A late terminal request is always uncertain. The settings
                // view must not wait for a stalled child to honor SIGTERM.
                if openCode != nil { finish(.failure(error)) }
            }
            return
        }
        if process.isRunning { process.terminate() }
        else if continuation != nil { finish(.failure(error)) }
    }

    private func terminated(status: Int32) {
        exitStatus = status
        if let stopped { finish(.failure(stopped)); return }
        completeIfReady()
    }

    private func received(_ result: Result<Data, CLIOutputDrain.Failure>) {
        guard continuation != nil, stopped == nil else { return }
        switch result {
        case .failure(let error): stop(modelDispatch ? NativeModelDispatch.StartError.unconfirmed : error)
        case .success(let bytes):
            output = bytes
            completeIfReady()
        }
    }

    private func completeIfReady() {
        guard let status = exitStatus, let output else { return }
        guard status == 0 else {
            if modelDispatch {
                if let refusal = NativeModelDispatch.refusal(in: output) {
                    finish(.failure(refusal))
                } else {
                    finish(.failure(NativeModelDispatch.StartError.unconfirmed))
                }
            } else {
                finish(.failure(CloudHostLinker.failure("Could not connect this Mac. Update the Vapor CLI and try again.")))
            }
            return
        }
        finish(.success(output))
    }

    private func finish(_ result: Result<Data, any Error>) {
        guard let continuation else { return }
        self.continuation = nil
        timer?.cancel()
        timer = nil
        continuation.resume(with: result)
    }
}

// DispatchIO delivers bytes on this private serial queue until EOF. The child can finish
// a reply larger than a pipe, and cancellation closes the channel even if a child inherited it.
private final class CLIOutputDrain: @unchecked Sendable {
    enum Failure: LocalizedError {
        case tooLarge, unreadable
        var errorDescription: String? {
            self == .tooLarge ? "The Vapor CLI output exceeded the size limit." : "Could not read the Vapor CLI output."
        }
    }

    private let queue = DispatchQueue(label: "town.vapor.mac.cli-output")
    private let channel: DispatchIO
    private let limit: Int
    // Only the channel's serial callbacks touch these fields.
    private var bytes = Data()
    private var finished = false

    init(handle: FileHandle, limit: Int) {
        self.limit = limit
        channel = DispatchIO(type: .stream, fileDescriptor: handle.fileDescriptor, queue: queue) { _ in try? handle.close() }
        channel.setLimit(lowWater: 1)
        channel.setLimit(highWater: 16 * 1024)
    }

    func start(_ complete: @escaping @Sendable (Result<Data, Failure>) -> Void) {
        channel.read(offset: 0, length: Int.max, queue: queue) { [self] done, chunk, error in
            guard !finished else { return }
            if error != 0 {
                finished = true
                complete(.failure(.unreadable))
            } else if let chunk, chunk.count > limit - bytes.count {
                finished = true
                complete(.failure(.tooLarge))
            } else {
                if let chunk { bytes.append(contentsOf: chunk) }
                guard done else { return }
                finished = true
                complete(.success(bytes))
            }
            channel.close(flags: .stop)
        }
    }

    func cancel() { channel.close(flags: .stop) }
}
