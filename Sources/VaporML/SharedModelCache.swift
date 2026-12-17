// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CryptoKit
import Darwin
import Foundation
#if os(macOS)
import Security
#endif

public enum ModelStoreError: LocalizedError {
    case unavailable(String)
    public var errorDescription: String? {
        switch self { case .unavailable(let message): return message }
    }
}

public struct ModelFile: Codable, Hashable, Sendable {
    let path: String
    public let bytes: Int64
    let sha256: String
    let url: URL
}

public struct ModelManifest: Codable, Hashable, Sendable {
    let repository: String
    let revision: String
    public let files: [ModelFile]
    var name: String { repository.replacingOccurrences(of: "/", with: "--") + "@" + revision }

    init(repository: String, revision: String, files: [ModelFile]) throws {
        let repo = repository.components(separatedBy: "/")
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        func hex(_ value: String, length: Int) -> Bool {
            value.utf8.count == length && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        guard repo.count == 2, repo.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.unicodeScalars.allSatisfy(allowed.contains) }),
              hex(revision, length: 40), (1...1024).contains(files.count), Set(files.map(\.path)).count == files.count else {
            throw ModelStoreError.unavailable("Invalid model revision or repository.")
        }
        for file in files {
            let components = file.path.components(separatedBy: "/")
            guard file.bytes >= 0, hex(file.sha256, length: 64), file.url.scheme == "https", file.url.host != nil, file.url.user == nil, file.url.password == nil,
                  components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\\") && !$0.contains("\0") }) else {
                throw ModelStoreError.unavailable("Invalid model artifact in " + repository)
            }
        }
        self.repository = repository
        self.revision = revision
        self.files = files
    }

    enum CodingKeys: String, CodingKey { case repository, revision, files, version }
    public init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: CodingKeys.self)
        guard (try data.decodeIfPresent(Int.self, forKey: .version) ?? 1) == 1 else {
            throw ModelStoreError.unavailable("Unsupported model cache schema.")
        }
        try self.init(repository: data.decode(String.self, forKey: .repository), revision: data.decode(String.self, forKey: .revision),
                      files: data.decode([ModelFile].self, forKey: .files))
    }
    public func encode(to encoder: Encoder) throws {
        var data = encoder.container(keyedBy: CodingKeys.self)
        try data.encode(1, forKey: .version)
        try data.encode(repository, forKey: .repository)
        try data.encode(revision, forKey: .revision)
        try data.encode(files, forKey: .files)
    }
}

enum ModelStoreLocation {
    static func root() -> URL {
        let fm = FileManager.default
        #if os(macOS)
        let group = "8AAP53VTW3.com.hraness.models"
        var signingCode: SecCode?
        var staticCode: SecStaticCode?
        var signingInfo: CFDictionary?
        if SecCodeCopySelf([], &signingCode) == errSecSuccess, let signingCode,
           SecCodeCopyStaticCode(signingCode, [], &staticCode) == errSecSuccess, let staticCode,
           SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &signingInfo) == errSecSuccess,
           let signature = signingInfo as? [String: Any], signature[kSecCodeInfoTeamIdentifier as String] as? String == "8AAP53VTW3",
           let task = SecTaskCreateFromSelf(nil),
           let groups = SecTaskCopyValueForEntitlement(task, "com.apple.security.application-groups" as CFString, nil) as? [String], groups.contains(group),
           let shared = fm.containerURL(forSecurityApplicationGroupIdentifier: group) {
            return shared.appendingPathComponent("Models", isDirectory: true)
        }
        #elseif os(iOS)
        if let shared = fm.containerURL(forSecurityApplicationGroupIdentifier: "group.com.hraness.models") {
            return shared.appendingPathComponent("Models", isDirectory: true)
        }
        #endif
        return fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Hraness/Models", isDirectory: true)
    }
}

struct ModelStore: Sendable {
    var root: URL
    private var fm: FileManager { .default }
    init(root: URL) { self.root = root }

    func directory(_ components: [String], create: Bool) throws -> URL {
        if create { try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        var cursor = root
        for part in components {
            cursor.appendPathComponent(part, isDirectory: true)
            if create, mkdir(cursor.path, 0o700) != 0, errno != EEXIST { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            var info = stat()
            guard lstat(cursor.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
                throw ModelStoreError.unavailable("Invalid model directory " + cursor.lastPathComponent)
            }
        }
        return cursor
    }

    func installedEntry(for manifest: ModelManifest) -> URL? {
        guard let entries = try? directory([".entries"], create: false), let model = try? directory([manifest.name], create: false) else { return nil }
        let receipt = entries.appendingPathComponent(manifest.name + ".json")
        var info = stat()
        guard lstat(receipt.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 4_194_304,
              let bytes = try? Data(contentsOf: receipt), let record = try? JSONDecoder().decode(ModelManifest.self, from: bytes),
              record.repository == manifest.repository, record.revision == manifest.revision,
              Set(record.files) == Set(manifest.files) else { return nil }
        return model
    }

    func verifiedEntry(for manifest: ModelManifest) throws -> URL? {
        guard let model = installedEntry(for: manifest) else { return nil }
        try verifyDirectory(model, manifest: manifest)
        return model
    }

    func verifyDirectory(_ directory: URL, manifest: ModelManifest, verifyContents: Bool = true) throws {
        let expected = Set(manifest.files.map(\.path))
        var actual = Set<String>()
        func walk(_ parent: URL, _ prefix: String) throws {
            guard prefix.count < 2048 else { throw ModelStoreError.unavailable("Invalid model directory nesting.") }
            for item in try fm.contentsOfDirectory(atPath: parent.path) {
                let child = parent.appendingPathComponent(item)
                var info = stat()
                guard lstat(child.path, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
                switch info.st_mode & S_IFMT {
                case S_IFDIR: try walk(child, prefix + item + "/")
                case S_IFREG: actual.insert(prefix + item)
                default: throw ModelStoreError.unavailable("Unexpected link in model directory.")
                }
            }
        }
        try walk(directory, "")
        guard actual == expected else { throw ModelStoreError.unavailable("The model file list does not match its manifest.") }
        if verifyContents {
            for file in manifest.files { try Self.verify(directory.appendingPathComponent(file.path), file) }
        }
    }

    static func verify(_ url: URL, _ file: ModelFile) throws {
        let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
        let stream = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? stream.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == file.bytes else {
            throw ModelStoreError.unavailable("Incorrect size for " + file.path)
        }
        var hash = SHA256()
        while try autoreleasepool(invoking: {
            try Task.checkCancellation()
            guard let data = try stream.read(upToCount: 2 * 1024 * 1024), !data.isEmpty else { return false }
            hash.update(data: data)
            return true
        }) {}
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == file.sha256 else {
            throw ModelStoreError.unavailable("Checksum mismatch for " + file.path)
        }
    }

    @discardableResult
    func recordUses(appIdentifier: String, manifests: [ModelManifest], wait: Bool = true) throws -> Bool {
        struct Uses: Encodable { let version = 1; let app: String; let models: [String] }
        let locks = try directory([".locks"], create: true)
        let fd = Darwin.open(locks.appendingPathComponent("vapor-uses.lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(fd) }
        guard flock(fd, wait ? LOCK_EX : LOCK_EX | LOCK_NB) == 0 else {
            if !wait && errno == EWOULDBLOCK { return false }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let directory = try directory([".uses"], create: true)
        let installed = manifests.filter { installedEntry(for: $0) != nil }
        let data = try JSONEncoder().encode(Uses(app: appIdentifier, models: installed.map(\.name).sorted()))
        try data.write(to: directory.appendingPathComponent(appIdentifier + ".json"), options: .atomic)
        return true
    }
}

struct ModelTransfer: Sendable {
    var automatic = false
    var progress: (@Sendable (Int64) -> Void)?

    var configuration: URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = automatic ? 120 : 24 * 60 * 60
        if automatic {
            // Enforce this on every request, including redirects and changes of network.
            config.httpCookieStorage = nil
            config.urlCredentialStorage = nil
            config.allowsExpensiveNetworkAccess = false
            config.allowsConstrainedNetworkAccess = false
            config.allowsCellularAccess = false
            config.waitsForConnectivity = false
            config.timeoutIntervalForRequest = 20
        }
        return config
    }
}

/// URLSession reports the current file. Include previously verified files on a retry.
private final class ModelFileProgress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var observation: NSKeyValueObservation?
    private var last: Int64 = 0
    private let size: Int64
    private let offset: Int64
    private let progress: @Sendable (Int64) -> Void

    init(size: Int64, offset: Int64, progress: @escaping @Sendable (Int64) -> Void) {
        self.size = size
        self.offset = offset
        self.progress = progress
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        let token = task.observe(\.countOfBytesReceived) { [weak self] task, _ in
            guard let self else { return }
            let count = task.countOfBytesReceived
            // Stop an oversized response before it can fill the disk. The exact decoded
            // size and hash are checked separately, including for compressed transfers.
            guard count >= 0 else { return }
            if count - self.size > 65_536 { task.cancel(); return }
            let changed = self.lock.withLock {
                guard count - self.last >= max(1, self.size / 100) else { return false }
                self.last = count
                return true
            }
            if changed { self.progress(self.offset + min(count, self.size)) }
        }
        lock.withLock { observation = token }
    }
}

struct ModelInstaller: Sendable {
    let store: ModelStore
    let manifest: ModelManifest
    var transfer = ModelTransfer()

    /// Receipts keep the original pinned manifest, so a change of download host
    /// preserves cache recognition for both new clients and previously shipped clients.
    func install(downloadURL: @Sendable (ModelFile) -> URL = { $0.url }) async throws -> URL {
        try Task.checkCancellation()
        let locks = try store.directory([".locks"], create: true)
        let lock = Darwin.open(locks.appendingPathComponent(manifest.name + ".lock").path, O_CREAT | O_NOFOLLOW | O_RDWR | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(lock) }
        while flock(lock, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            try await Task.sleep(for: .milliseconds(250))
        }
        if let current = try store.verifiedEntry(for: manifest) { return current }

        var root = store.root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)
        let entries = try store.directory([".entries"], create: true)
        let destination = store.root.appendingPathComponent(manifest.name)
        var existing = stat()
        if lstat(destination.path, &existing) == 0 {
            // Recover an interrupted publication without replacing any existing files.
            guard existing.st_mode & S_IFMT == S_IFDIR else { throw CocoaError(.fileWriteFileExists) }
            try store.verifyDirectory(destination, manifest: manifest)
        } else {
            let stageParts = [".partial", "vapor-install", manifest.name]
            let stage = try store.directory(stageParts, create: true)
            let session = URLSession(configuration: transfer.configuration)
            defer { session.invalidateAndCancel() }
            var completed: Int64 = 0
            for file in manifest.files {
                try Task.checkCancellation()
                transfer.progress?(completed)
                let offset = completed
                guard file.bytes <= Int64.max - completed else { throw CocoaError(.fileReadTooLarge) }
                completed += file.bytes
                let components = file.path.components(separatedBy: "/")
                let folder = try store.directory(stageParts + components.dropLast(), create: true)
                let output = folder.appendingPathComponent(components.last!)
                if FileManager.default.fileExists(atPath: output.path) {
                    do {
                        try ModelStore.verify(output, file)
                        continue
                    } catch is ModelStoreError {
                        let quarantine = try store.directory([".partial", "vapor-quarantine"], create: true)
                        try FileManager.default.moveItem(at: output, to: quarantine.appendingPathComponent(UUID().uuidString))
                    }
                }
                let tracker = transfer.progress.map { ModelFileProgress(size: file.bytes, offset: offset, progress: $0) }
                let (download, response) = try await session.download(from: downloadURL(file), delegate: tracker)
                defer { try? FileManager.default.removeItem(at: download) }
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                try ModelStore.verify(download, file)
                try FileManager.default.moveItem(at: download, to: output)
            }
            transfer.progress?(completed)
            try store.verifyDirectory(stage, manifest: manifest, verifyContents: false)
            try Task.checkCancellation()
            try FileManager.default.moveItem(at: stage, to: destination)
        }
        try JSONEncoder().encode(manifest).write(to: entries.appendingPathComponent(manifest.name + ".json"), options: .atomic)
        return destination
    }
}
