// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import AppKit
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
    private var process: Process?
    private var privateDir: URL?
    private var urlPollTask: Task<Void, Never>?
    private var isCancelled = false
    private let outputBuffer = LockedOutputBuffer()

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
        isCancelled = false

        guard let command = HarnessLoginOutput.shellCommand(for: provider, plan: plan) else {
            onComplete(.failure(NSError(
                domain: "HarnessLoginRunner",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Provider '\(provider.rawValue)' does not support sign-in."]
            )))
            return
        }

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory
            .appendingPathComponent("vapor-harness-login-\(UUID().uuidString.lowercased())", isDirectory: true)
        do {
            try fm.createDirectory(
                at: tempDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tempDir.path)
        } catch {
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
            cleanupPrivateDir()
            onComplete(.failure(error))
            return
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: configuration.shellPath)
        proc.arguments = configuration.shellArguments + [command]
        var env = configuration.environment
        // Intercept `$BROWSER` so CLIs that respect it (like `claude auth login`) hand
        // the authorize URL to Vapor instead of spawning an untracked browser call.
        env["BROWSER"] = helper.path
        proc.environment = env
        proc.standardInput = FileHandle.nullDevice

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let buffer = outputBuffer
        let handleChunk: @Sendable (Data) -> Void = { [weak self] data in
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            let newLines = buffer.append(chunk)
            for line in newLines {
                if let url = HarnessLoginOutput.extractAuthURL(from: line) {
                    Task { @MainActor [weak self] in
                        guard let self, !self.isCancelled else { return }
                        onAuthURL(url)
                    }
                }
            }
        }

        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            } else {
                handleChunk(data)
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            } else {
                handleChunk(data)
            }
        }

        proc.terminationHandler = { [weak self] terminated in
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            let remainingOut = outPipe.fileHandleForReading.readDataToEndOfFile()
            if !remainingOut.isEmpty, let s = String(data: remainingOut, encoding: .utf8) {
                _ = buffer.append(s)
            }
            let remainingErr = errPipe.fileHandleForReading.readDataToEndOfFile()
            if !remainingErr.isEmpty, let s = String(data: remainingErr, encoding: .utf8) {
                _ = buffer.append(s)
            }
            let status = terminated.terminationStatus
            let combinedOutput = buffer.snapshot()
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.urlPollTask?.cancel()
                self.urlPollTask = nil
                self.process = nil
                self.cleanupPrivateDir()
                guard !self.isCancelled else { return }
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
            try proc.run()
            self.process = proc
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            cleanupPrivateDir()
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
                        guard let self, !self.isCancelled else { return }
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
        isCancelled = true
        urlPollTask?.cancel()
        urlPollTask = nil
        if let proc = process {
            if proc.isRunning {
                proc.terminate()
            }
            process = nil
        }
        cleanupPrivateDir()
    }

    private func cleanupPrivateDir() {
        if let dir = privateDir {
            try? FileManager.default.removeItem(at: dir)
            privateDir = nil
        }
    }
}

/// Thread-safe bounded line buffer for streaming CLI stdout/stderr without blocking MainActor.
private final class LockedOutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var partial = ""
    private var lines: [String] = []
    private let maxLines = 64

    func append(_ chunk: String) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        partial.append(chunk)
        let parts = partial.components(separatedBy: .newlines)
        guard parts.count > 1 else { return [] }
        let completed = Array(parts.dropLast())
        partial = parts.last ?? ""
        lines.append(contentsOf: completed)
        if lines.count > maxLines {
            lines.removeFirst(lines.count - maxLines)
        }
        return completed
    }

    func snapshot() -> String {
        lock.lock()
        defer { lock.unlock() }
        var all = lines
        if !partial.isEmpty {
            all.append(partial)
        }
        return all.joined(separator: "\n")
    }
}
#endif
