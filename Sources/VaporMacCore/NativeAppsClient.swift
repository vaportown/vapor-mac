// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(VaporCoreBindings)
import VaporCoreBindings
#endif

public struct NativeAppsError: LocalizedError, Equatable, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public protocol NativeAppsServing: Sendable {
    func perform(_ command: NativeAppsCommand, revision: UInt64?) async throws -> NativeAppsSnapshot
    func preview(_ url: URL, revision: UInt64) async throws -> (NativeAppsSnapshot, String)
}

/// Disk operations, cryptography, and decoding belong off the main actor. The device
/// chooses the directory once. No daemon, selected host, or account participates.
public actor NativeAppsClient: NativeAppsServing {
    private struct Request: Encodable {
        let revision: UInt64?
        let command: NativeAppsCommand
    }

    private let root: URL?
    private let useSystemLocation: Bool
    public init(directory: URL?) {
        root = directory
        useSystemLocation = false
    }

    public init() {
        root = nil
        useSystemLocation = true
    }

    /// Journeys and tests must inject a temporary directory. No argument or
    /// environment value can choose an alternative location for a signing key.
    static func personalDirectory(home: URL, arguments: [String], environment: [String: String]) -> URL? {
        let unattended = [
            "VAPOR_MAC_STATE_PATH", "VAPOR_MAC_MENU_BAR_JOURNEY", "VAPOR_MAC_SPEECH_SERVICE_JOURNEY",
            "VAPOR_MAC_MAIN_WINDOW_SHOT", "VAPOR_MAC_MAIN_WINDOW_SCRIPT", "XCTestConfigurationFilePath",
            "XCTestBundlePath", "VAPOR_SESSION_ID", "VAPOR_SESSION_TOKEN", "VAPOR_ACCOUNT_ID", "VAPOR_TASK_ID",
            "VAPOR_SESSION_CREDENTIAL", "VAPOR_SESSION_LINK_CREDENTIAL",
        ]
        guard arguments.first.map({ URL(fileURLWithPath: $0).lastPathComponent }) != "xctest",
              !SessionMarksFile.renderArguments.contains(where: arguments.contains),
              !unattended.contains(where: { environment[$0] != nil }) else { return nil }
        return home.appendingPathComponent(".local/share/vapor/apps", isDirectory: true)
    }

    private func directory() throws -> URL {
        if !useSystemLocation {
            guard let root, root.isFileURL else { throw NativeAppsError("Apps require a local folder.") }
            return root
        }
        #if os(iOS)
        let files = FileManager.default
        let support = try files.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true)
        var parent = support.appendingPathComponent("LocalApps", isDirectory: true)
        try files.createDirectory(at: parent, withIntermediateDirectories: true,
                                  attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try parent.setResourceValues(attributes)
        return parent.appendingPathComponent("apps", isDirectory: true)
        #else
        // Share this Mac's terminal library, independently of the selected host.
        guard let folder = Self.personalDirectory(home: URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true),
                                                  arguments: CommandLine.arguments,
                                                  environment: ProcessInfo.processInfo.environment) else {
            throw NativeAppsError("Open Vapor from Applications to use your apps.")
        }
        return folder
        #endif
    }

    // spec[impl app.native.local+3]
    public func perform(_ command: NativeAppsCommand, revision: UInt64?) throws -> NativeAppsSnapshot {
        #if canImport(VaporCoreBindings)
        let data = try JSONEncoder().encode(Request(revision: revision, command: command))
        do {
            let json = try VaporCoreBindings.nativeApps(
                directory: directory().path, request: String(decoding: data, as: UTF8.self)
            )
            return try JSONDecoder().decode(NativeAppsSnapshot.self, from: Data(json.utf8))
        } catch let error as SurfaceError {
            switch error {
            case .Invalid(let message), .Unavailable(let message): throw NativeAppsError(message)
            }
        }
        #else
        throw NativeAppsError("This build has no app library.")
        #endif
    }

    public func preview(_ url: URL, revision: UInt64) throws -> (NativeAppsSnapshot, String) {
        let file = try Self.read(url)
        return (try perform(.previewOpen(file: file), revision: revision), file)
    }

    /// Only read the selected regular file, bounded even if another process appends to it.
    /// Keep the exact bytes in memory through review. Never reopen a path to confirm.
    static func read(_ url: URL) throws -> String {
        let refused = NativeAppsError("Choose a local app file of up to 8 KB.")
        guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost" else {
            throw refused
        }
        #if canImport(Darwin)
        let scope = url.startAccessingSecurityScopedResource()
        defer { if scope { url.stopAccessingSecurityScopedResource() } }
        #endif
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw refused }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var meta = stat()
        guard fstat(fd, &meta) == 0, meta.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              meta.st_size > 0, meta.st_size <= 8192 else { throw refused }
        var bytes = Data()
        while bytes.count <= 8192,
              let chunk = try handle.read(upToCount: 8193 - bytes.count), !chunk.isEmpty {
            bytes.append(chunk)
        }
        guard bytes.count == meta.st_size, bytes.count <= 8192,
              let file = String(data: bytes, encoding: .utf8),
              file.utf8.elementsEqual(bytes) else { throw refused }
        return file
    }
}
