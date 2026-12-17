// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CryptoKit
import Darwin
import Foundation
import Security

/// Install one signed command in the first directory on the local service's PATH.
/// Downloading, hashing, unpacking, and signature checks all run off the main actor.
struct ClientInstaller: Sendable {
    static let maxBytes: Int64 = 768 * 1024 * 1024

    enum Step: Equatable, Sendable {
        case checking, downloading(Int?), verifying
    }
    typealias Progress = @Sendable (Step) -> Void

    let directories: [String]
    init(directories: [String] = RexInstaller.managedCommandDirectories()) {
        self.directories = directories
    }

    func installed(_ client: ProviderClient) -> Bool {
        command(client) != nil
    }

    private func command(_ client: ProviderClient) -> URL? {
        for directory in directories {
            let file = URL(fileURLWithPath: directory).appendingPathComponent(client.rawValue)
            var info = stat()
            if stat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
               FileManager.default.isExecutableFile(atPath: file.path) { return file }
        }
        return nil
    }

    /// A manual check can confirm the local login without the host's Python
    /// status-line helper. Never launch a shell, ask for credentials or read output.
    @concurrent func antigravitySignedIn() async -> Bool {
        guard let file = command(.agy)?.resolvingSymlinksInPath(), !Task.isCancelled,
              (try? verifySignature(file, client: .agy)) != nil,
              !Task.isCancelled else { return false }
        let process = Self.statusProcess(file, home: FileManager.default.homeDirectoryForCurrentUser.path)
        return SetupCommand.run(process, timeout: 6)
    }

    static func statusProcess(_ file: URL, home: String) -> Process {
        let process = Process()
        process.executableURL = file
        process.arguments = ["login", "--status"]
        process.environment = ["HOME": home, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                               "AGY_CLI_DISABLE_AUTO_UPDATE": "true", "BROWSER": "/usr/bin/false"]
        return process
    }

    func install(_ client: ProviderClient, progress: @escaping Progress) async throws {
        guard !installed(client) else { return }
        let folder = try installationFolder()
        var info = stat()
        guard fstatat(folder.bin.fileDescriptor, client.rawValue, &info, AT_SYMLINK_NOFOLLOW) != 0,
              errno == ENOENT else { throw ClientInstallError.conflict }

        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 600
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        #if arch(arm64)
        let arm64 = true
        #else
        let arm64 = false
        #endif
        let release = try await client.release(arm64: arm64) { url in
            try Task.checkCancellation()
            let file = try await download(url, session: session, limit: 1_048_576, progress: nil)
            defer { try? FileManager.default.removeItem(at: file) }
            return try Data(contentsOf: file)
        }
        progress(.downloading(nil))
        let payload = try await download(release.url, session: session, limit: release.bytes ?? Self.maxBytes, progress: progress)
        defer { try? FileManager.default.removeItem(at: payload) }
        try Task.checkCancellation()
        progress(.verifying)
        try verifyDownload(payload, release: release)
        let stage = try folder.makeStage()
        defer { try? FileManager.default.removeItem(at: stage) }
        let executable = stage.appendingPathComponent(client.rawValue)
        if let member = release.member {
            try unpack(member, from: payload, to: executable)
        } else {
            try FileManager.default.copyItem(at: payload, to: executable)
        }
        guard chmod(executable.path, 0o755) == 0 else { throw ClientInstallError.storage }
        try verifySignature(executable, client: client)
        try Task.checkCancellation()
        guard !installed(client) else { return }
        try folder.publish(executable, as: client)
    }

    /// Do not follow a redirected bin directory or overwrite a command installed
    /// elsewhere while the download was in flight.
    func installationFolder() throws -> InstallationFolder {
        guard let directory = directories.first else { throw ClientInstallError.storage }
        return try InstallationFolder(url: URL(fileURLWithPath: directory, isDirectory: true))
    }

    /// Keep both directories open across the download. Even a change after the last
    /// identity check cannot redirect the final link to a different directory.
    struct InstallationFolder {
        let url: URL
        private let parent: FileHandle
        let bin: FileHandle

        init(url: URL) throws {
            self.url = url
            func folder(_ name: String, in base: Int32) throws -> FileHandle {
                guard mkdirat(base, name, 0o755) == 0 || errno == EEXIST else { throw ClientInstallError.storage }
                let fd = openat(base, name, O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_RDONLY)
                guard fd >= 0 else { throw ClientInstallError.storage }
                let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                var info = stat()
                guard fstat(fd, &info) == 0, Self.privateDirectory(info) else { throw ClientInstallError.storage }
                return handle
            }
            parent = try folder(url.deletingLastPathComponent().path, in: AT_FDCWD)
            bin = try folder(url.lastPathComponent, in: parent.fileDescriptor)
            try validate()
        }

        private static func privateDirectory(_ info: stat) -> Bool {
            info.st_mode & S_IFMT == S_IFDIR && info.st_uid == geteuid() && info.st_mode & 0o022 == 0
        }

        private func validate() throws {
            for (path, handle) in [(url.deletingLastPathComponent(), parent), (url, bin)] {
                var original = stat(), current = stat()
                guard fstat(handle.fileDescriptor, &original) == 0, lstat(path.path, &current) == 0,
                      Self.privateDirectory(current), current.st_dev == original.st_dev,
                      current.st_ino == original.st_ino else { throw ClientInstallError.storage }
            }
        }

        func makeStage() throws -> URL {
            try validate()
            // A private temporary directory on the target volume keeps extraction
            // and cleanup independent of changes to the service's command path.
            return try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                               appropriateFor: url, create: true)
        }

        func publish(_ executable: URL, as client: ProviderClient) throws {
            try validate()
            guard linkat(AT_FDCWD, executable.path, bin.fileDescriptor, client.rawValue, 0) == 0 else {
                throw errno == EEXIST ? ClientInstallError.conflict : ClientInstallError.storage
            }
        }
    }

    private func download(_ url: URL, session: URLSession, limit: Int64, progress: Progress?) async throws -> URL {
        let delegate = Transfer(limit: limit, report: progress)
        let (file, response) = try await session.download(from: url, delegate: delegate)
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.url == url,
              let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0, size <= limit else {
            try? FileManager.default.removeItem(at: file)
            throw ClientInstallError.release
        }
        return file
    }

    func verifyDownload(_ url: URL, release: ProviderClient.Release) throws {
        func hash<H: HashFunction>(_ type: H.Type) throws -> String {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            var hasher = H()
            var size: Int64 = 0
            while let block = try file.read(upToCount: 1024 * 1024), !block.isEmpty {
                try Task.checkCancellation()
                size += Int64(block.count)
                hasher.update(data: block)
            }
            guard release.bytes == nil || size == release.bytes else { throw ClientInstallError.verification }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }
        let digest = try release.digest.count == 128 ? hash(SHA512.self) : hash(SHA256.self)
        guard digest == release.digest else { throw ClientInstallError.verification }
    }

    /// tar writes the selected member to stdout. No path, link, or permission
    /// from the archive is ever applied to the destination filesystem.
    func unpack(_ member: String, from archive: URL, to executable: URL) throws {
        let fd = Darwin.open(executable.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ClientInstallError.storage }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        let pipe = Pipe()
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-xOzf", archive.path, "--", member]
        tar.environment = ["PATH": "/usr/bin:/bin"]
        tar.standardInput = FileHandle.nullDevice
        tar.standardOutput = pipe
        tar.standardError = FileHandle.nullDevice
        try tar.run()
        let deadline = DispatchWorkItem { if tar.isRunning { tar.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: deadline)
        defer {
            deadline.cancel()
            try? pipe.fileHandleForReading.close()
            if tar.isRunning { tar.terminate() }
        }
        var size: Int64 = 0
        while let chunk = try pipe.fileHandleForReading.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            size += Int64(chunk.count)
            guard size <= Self.maxBytes else { throw ClientInstallError.verification }
            try file.write(contentsOf: chunk)
        }
        tar.waitUntilExit()
        guard tar.terminationStatus == 0, size > 0 else { throw ClientInstallError.verification }
    }

    func verifySignature(_ executable: URL, client: ProviderClient) throws {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
            .union(.enforceRevocationChecks)
        guard SecStaticCodeCreateWithPath(executable as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(client.codeRequirement as CFString, [], &requirement) == errSecSuccess,
              let requirement, SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
        else { throw ClientInstallError.verification }
    }

    /// Limit redraws to one per percent and reject redirects even for metadata.
    private final class Transfer: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let limit: Int64
        let report: Progress?
        private let lock = NSLock()
        private var observation: NSKeyValueObservation?
        private var percent = -1

        init(limit: Int64, report: Progress?) {
            self.limit = limit
            self.report = report
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }

        func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
            let token = task.observe(\.countOfBytesReceived) { [weak self] task, _ in
                guard let self else { return }
                let received = task.countOfBytesReceived
                let expected = task.countOfBytesExpectedToReceive
                if received > limit || expected > limit {
                    task.cancel()
                    return
                }
                guard let report, received >= 0, expected > 0 else { return }
                let next = min(100, Int(received * 100 / expected))
                let changed = lock.withLock {
                    guard next > percent else { return false }
                    percent = next
                    return true
                }
                if changed { report(.downloading(next)) }
            }
            lock.withLock { observation = token }
        }
    }
}
