// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Darwin
import Foundation
import VaporMacCore

/// One child owns the directory handles. EOF closes the visit. Never start
/// another process to recover a lost reply or repeat a withdrawn selection.
@MainActor final class FolderVisitCommand: NearbyFolder.Channel {
    private let child: Process
    private let input: FileHandle
    private let output: FileHandle
    private let check: @MainActor () throws -> Void
    private var closed = false
    private var busy = false

    init(directory: NearbyFolder.Root, host: String, check: @escaping @MainActor () throws -> Void) throws {
        try CloudHostLinker.requirePerson()
        try check()
        var environment = ProcessInfo.processInfo.environment
        guard !host.isEmpty, environment["VAPOR_HOST_ID"] == nil, !directory.identity.isEmpty else {
            throw CocoaError(.fileReadNoPermission)
        }
        let executable = try CloudHostLinker.installedCLI()
        let process = Process()
        let incoming = Pipe()
        let outgoing = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["files", "directory", "--stdin"]
        process.currentDirectoryURL = directory.url
        environment["VAPOR_DAEMON_URL"] = DaemonEndpoint.defaultLocal.rawString
        environment["VAPOR_DIRECTORY_HOST_ID"] = host
        environment["VAPOR_DIRECTORY_ROOT_ID"] = directory.identity
        process.environment = environment
        process.standardInput = incoming
        process.standardOutput = outgoing
        process.standardError = FileHandle.nullDevice
        self.check = check
        child = process
        input = incoming.fileHandleForWriting
        output = outgoing.fileHandleForReading
        let fd = input.fileDescriptor
        guard fcntl(fd, F_SETNOSIGPIPE, 1) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              fcntl(output.fileDescriptor, F_SETFL, O_NONBLOCK) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        process.terminationHandler = { _ in withExtendedLifetime(directory) {} }
        try process.run()
    }

    func close() {
        guard !closed else { return }
        closed = true
        try? input.close()
        // Allow the CLI to drop its handles normally, even during a read.
        Task { [child] in
            try? await Task.sleep(for: .seconds(6))
            if child.isRunning { child.terminate() }
        }
    }

    func exchange(_ line: Data) async throws -> Data {
        guard !closed, !busy, child.isRunning, !Task.isCancelled else { throw CancellationError() }
        busy = true
        defer { busy = false }
        do {
            try check()
            let bytes = try await Self.transfer(line, input: input, output: output)
            guard !closed, child.isRunning, !Task.isCancelled else { throw CancellationError() }
            try check()
            return bytes
        } catch {
            close()
            throw error
        }
    }

    /// Finish one complete JSON line, with a single deadline across all reads.
    /// A stalled or broken pipe cannot block app rendering or the next visit.
    nonisolated static func transfer(_ line: Data, input: FileHandle, output: FileHandle,
                                     timeout: Duration = .seconds(5)) async throws -> Data {
        guard (1...512).contains(line.count), !line.contains(10), !line.contains(13) else {
            throw CocoaError(.coderInvalidValue)
        }
        let deadline = ContinuousClock.now + timeout
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result {
                    try input.write(contentsOf: line + Data([10]))
                    let limit = 352 * 1024
                    var buffer = Data()
                    var chunk = [UInt8](repeating: 0, count: 16 * 1024)
                    var descriptor = pollfd(fd: output.fileDescriptor, events: Int16(POLLIN), revents: 0)
                    while ContinuousClock.now < deadline {
                        let ready = poll(&descriptor, 1, 100)
                        if ready == 0 || ready < 0 && errno == EINTR { continue }
                        guard ready > 0, descriptor.revents & Int16(POLLIN) != 0 else {
                            throw CocoaError(.fileReadCorruptFile)
                        }
                        // FileHandle.read(upToCount:) can wait for the whole
                        // buffer or EOF. A live child keeps its stdout open
                        // between replies. Read only what is available now.
                        let count = chunk.withUnsafeMutableBytes {
                            Darwin.read(descriptor.fd, $0.baseAddress, $0.count)
                        }
                        if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                        guard count > 0, buffer.count + count <= limit + 1 else {
                            throw CocoaError(.fileReadCorruptFile)
                        }
                        let fragment = chunk.prefix(count)
                        if let end = fragment.firstIndex(of: 10) {
                            guard end == fragment.endIndex - 1, !buffer.isEmpty || end > 0,
                                  buffer.count + end <= limit, ContinuousClock.now < deadline else {
                                throw CocoaError(.fileReadCorruptFile)
                            }
                            buffer.append(contentsOf: fragment[..<end])
                            return buffer
                        }
                        buffer.append(contentsOf: fragment)
                    }
                    throw URLError(.timedOut)
                })
            }
        }
    }
}
