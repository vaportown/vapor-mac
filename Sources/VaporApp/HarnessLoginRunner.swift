// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import AppKit
import Darwin
import Foundation
import VaporMacCore

/// Live state of an in-app, terminal-free harness sign-in.
enum HarnessLoginState: Equatable {
    case idle
    case starting(provider: ProviderKind, plan: ProfileLoginPlan?)
    case awaitingBrowser(provider: ProviderKind, plan: ProfileLoginPlan?, authURL: URL?)
    case finalizing(provider: ProviderKind)
    case failed(provider: ProviderKind, message: String)

    var isActive: Bool {
        switch self {
        case .starting, .awaitingBrowser, .finalizing:
            return true
        case .idle, .failed:
            return false
        }
    }

    var isFinalizing: Bool {
        if case .finalizing = self { return true }
        return false
    }

    var activeProvider: ProviderKind? {
        switch self {
        case .idle:
            return nil
        case .starting(let provider, _),
             .awaitingBrowser(let provider, _, _),
             .finalizing(let provider),
             .failed(let provider, _):
            return provider
        }
    }

    var activePlan: ProfileLoginPlan? {
        switch self {
        case .starting(_, let plan), .awaitingBrowser(_, let plan, _):
            return plan
        case .idle, .finalizing, .failed:
            return nil
        }
    }

    var authURL: URL? {
        if case .awaitingBrowser(_, _, let url) = self {
            return url
        }
        return nil
    }
}

/// Runs `claude auth login`, `codex login`, or `agy login` as a managed subprocess
/// without opening Terminal.app. Captures the OAuth link via a private `$BROWSER`
/// helper and/or CLI output so Vapor can open it directly and track completion.
@MainActor
final class HarnessLoginRunner {
    struct Configuration: Sendable {
        var shellPath: String
        var shellArguments: [String]
        var environment: [String: String]
        var openURL: @MainActor @Sendable (URL) -> Void

        static var live: Configuration {
            Configuration(
                shellPath: "/bin/zsh",
                shellArguments: ["-l", "-c"],
                environment: ProcessInfo.processInfo.environment,
                openURL: { url in
                    NSWorkspace.shared.open(url)
                }
            )
        }
    }

    private let configuration: Configuration
    private var activeRunID: UUID?
    private var process: Process?
    private var outPipe: LoginOutputPipe?
    private var errPipe: LoginOutputPipe?
    private var privateDir: URL?
    private var urlPollTask: Task<Void, Never>?

    init(configuration: Configuration = .live) {
        self.configuration = configuration
    }

    func start(
        provider: ProviderKind,
        plan: ProfileLoginPlan?,
        onAuthURL: @escaping @MainActor (URL) -> Void,
        onComplete: @escaping @MainActor (Result<Void, Error>) -> Void
    ) {
        cancel()
        let runID = UUID()
        activeRunID = runID

        guard let command = HarnessLoginOutput.shellCommand(for: provider, plan: plan) else {
            activeRunID = nil
            onComplete(.failure(NSError(
                domain: "HarnessLoginRunner",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Provider '\(provider.rawValue)' does not support sign-in."]
            )))
            return
        }

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory
            .appendingPathComponent("vapor-harness-login-\(runID.uuidString.lowercased())", isDirectory: true)
        do {
            try fm.createDirectory(
                at: tempDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tempDir.path)
        } catch {
            activeRunID = nil
            onComplete(.failure(error))
            return
        }
        privateDir = tempDir

        let urlPart = tempDir.appendingPathComponent("url.part")
        let urlFile = tempDir.appendingPathComponent("url")
        let helper = tempDir.appendingPathComponent("browser")
        let helperScript = """
        #!/bin/sh
        umask 077
        printf '%s' "$1" > \(ProfileLoginPlan.shellSingleQuote(urlPart.path)) && mv \(ProfileLoginPlan.shellSingleQuote(urlPart.path)) \(ProfileLoginPlan.shellSingleQuote(urlFile.path))
        """
        do {
            try Data(helperScript.utf8).write(to: helper, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        } catch {
            cleanupDir(tempDir)
            if activeRunID == runID {
                privateDir = nil
                activeRunID = nil
            }
            onComplete(.failure(error))
            return
        }

        // Run the login command inside a subshell that forwards termination signals
        // to its child so cancelling never leaves an orphaned CLI holding port 1455.
        let wrappedCommand = """
        \(command) &
        __vapor_child=$!
        trap 'kill -TERM "$__vapor_child" 2>/dev/null; wait "$__vapor_child" 2>/dev/null; exit 143' TERM INT HUP
        wait "$__vapor_child"
        """

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: configuration.shellPath)
        proc.arguments = configuration.shellArguments + [wrappedCommand]
        var env = configuration.environment
        // Intercept `$BROWSER` so CLIs that respect it (like `claude auth login`) hand
        // the authorize URL to Vapor instead of spawning an untracked browser call.
        env["BROWSER"] = helper.path
        proc.environment = env
        proc.standardInput = FileHandle.nullDevice

        let stdoutPipe = LoginOutputPipe()
        let stderrPipe = LoginOutputPipe()
        proc.standardOutput = stdoutPipe.pipe
        proc.standardError = stderrPipe.pipe
        self.outPipe = stdoutPipe
        self.errPipe = stderrPipe

        let buffer = LoginOutputBuffer()
        let handleChunk: @Sendable (Data, LoginOutputBuffer.Stream) -> Void = { [weak self] data, stream in
            guard !data.isEmpty else { return }
            let newLines = buffer.append(data, from: stream)
            for line in newLines {
                if let url = HarnessLoginOutput.extractAuthURL(from: line) {
                    Task { @MainActor [weak self] in
                        guard let self, self.activeRunID == runID else { return }
                        onAuthURL(url)
                    }
                }
            }
        }

        proc.terminationHandler = { [weak self] terminated in
            // The final bytes are for the error message only. A process
            // that has exited cannot continue a sign-in in the browser.
            _ = buffer.append(stdoutPipe.finish(), from: .stdout)
            _ = buffer.append(stderrPipe.finish(), from: .stderr)
            let status = terminated.terminationStatus
            let combinedOutput = buffer.snapshot()
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.cleanupDir(tempDir)
                guard self.activeRunID == runID else { return }
                self.urlPollTask?.cancel()
                self.urlPollTask = nil
                self.process = nil
                self.outPipe = nil
                self.errPipe = nil
                self.privateDir = nil
                self.activeRunID = nil
                if status == 0 {
                    onComplete(.success(()))
                } else {
                    let message = HarnessLoginOutput.sanitizeErrorMessage(combinedOutput, provider: provider)
                    onComplete(.failure(NSError(
                        domain: "HarnessLoginRunner",
                        code: Int(status),
                        userInfo: [NSLocalizedDescriptionKey: message]
                    )))
                }
            }
        }

        do {
            try stdoutPipe.start { handleChunk($0, .stdout) }
            try stderrPipe.start { handleChunk($0, .stderr) }
            try proc.run()
            self.process = proc
        } catch {
            stdoutPipe.cancel()
            stderrPipe.cancel()
            self.outPipe = nil
            self.errPipe = nil
            cleanupDir(tempDir)
            self.privateDir = nil
            self.activeRunID = nil
            onComplete(.failure(error))
            return
        }

        let openURL = configuration.openURL
        urlPollTask = Task { [weak self] in
            while !Task.isCancelled {
                if let raw = try? String(contentsOf: urlFile, encoding: .utf8) {
                    try? FileManager.default.removeItem(at: urlFile)
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let url = URL(string: trimmed), HarnessLoginOutput.isAllowedAuthURL(url) {
                        guard let self, self.activeRunID == runID else { return }
                        openURL(url)
                        onAuthURL(url)
                        return
                    }
                }
                try? await Task.sleep(for: .milliseconds(75))
            }
        }
    }

    func cancel() {
        activeRunID = nil
        urlPollTask?.cancel()
        urlPollTask = nil
        outPipe?.cancel()
        errPipe?.cancel()
        outPipe = nil
        errPipe = nil
        if let proc = process {
            if proc.isRunning {
                proc.terminate()
            }
            process = nil
        }
        if let dir = privateDir {
            cleanupDir(dir)
            privateDir = nil
        }
    }

    private func cleanupDir(_ dir: URL) {
        try? FileManager.default.removeItem(at: dir)
    }
}

/// Process termination can arrive before the last readability callback.
/// One owner serializes that callback, the final read and cancellation.
final class LoginOutputPipe: @unchecked Sendable {
    let pipe = Pipe()
    private let lock = NSLock()
    private var closed = false

    func start(_ receive: @escaping @Sendable (Data) -> Void) throws {
        // Do not hold up cancellation if a readiness event outlives its bytes.
        guard makeNonblocking(pipe.fileHandleForReading) else { throw POSIXError(.EIO) }
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let self else { return }
            let eof = self.lock.withLock {
                guard !self.closed else { return false }
                guard let bytes = readAvailableBytes(from: handle) else { return true }
                receive(bytes)
                return false
            }
            if eof { handle.readabilityHandler = nil }
        }
    }

    func cancel() { _ = close(drain: false) }
    func finish() -> Data { close(drain: true) }

    private func makeNonblocking(_ handle: FileHandle) -> Bool {
        let fd = handle.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        return flags >= 0 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0
    }

    private func close(drain: Bool) -> Data {
        let handle = pipe.fileHandleForReading
        handle.readabilityHandler = nil
        return lock.withLock {
            guard !closed else { return Data() }
            closed = true
            defer { try? handle.close() }
            // A descendant may still have the write end open. Never wait
            // for EOF or chase a writer beyond the buffered pipe capacity.
            guard drain, makeNonblocking(handle) else { return Data() }
            var tail = Data()
            for _ in 0..<64 {
                guard let data = readAvailableBytes(from: handle), !data.isEmpty else { break }
                tail.append(data)
            }
            return tail
        }
    }
}

/// Reads currently available bytes from a pipe without waiting to fill the buffer
/// and without raising an ObjC `NSFileHandleOperationException` on a closed FD.
private func readAvailableBytes(from handle: FileHandle) -> Data? {
    let fd = handle.fileDescriptor
    guard fd >= 0 else { return nil }
    var chunk = [UInt8](repeating: 0, count: 4096)
    var count: Int
    repeat {
        count = Darwin.read(fd, &chunk, chunk.count)
    } while count < 0 && errno == EINTR
    if count < 0 && errno == EAGAIN { return Data() }
    guard count > 0 else { return nil }
    return Data(chunk.prefix(count))
}

/// Thread-safe byte-buffered line collector so multi-byte UTF-8 sequences split across
/// pipe reads are decoded cleanly without dropping chunks.
final class LoginOutputBuffer: @unchecked Sendable {
    enum Stream { case stdout, stderr }

    private let lock = NSLock()
    // A newline on one pipe must never split a sign-in link on the other.
    private var partial: [Stream: Data] = [:]
    private var lines: [String] = []
    private let maxLines = 64

    func append(_ chunk: Data, from stream: Stream) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        var pending = partial.removeValue(forKey: stream) ?? Data()
        pending.append(chunk)
        var completed: [String] = []
        while let newlineIndex = pending.firstIndex(of: 0x0A) {
            let lineData = pending.subdata(in: pending.startIndex..<newlineIndex)
            pending.removeSubrange(pending.startIndex...newlineIndex)
            let decoded = String(decoding: lineData, as: UTF8.self)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            completed.append(decoded)
        }
        if !pending.isEmpty { partial[stream] = pending }
        if !completed.isEmpty {
            lines.append(contentsOf: completed)
            if lines.count > maxLines {
                lines.removeFirst(lines.count - maxLines)
            }
        }
        return completed
    }

    func snapshot() -> String {
        lock.lock()
        defer { lock.unlock() }
        var all = lines
        for stream in [Stream.stdout, .stderr] {
            if let bytes = partial[stream] { all.append(String(decoding: bytes, as: UTF8.self)) }
        }
        return all.joined(separator: "\n")
    }
}
#endif
