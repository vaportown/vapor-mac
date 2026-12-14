// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if canImport(VaporCoreBindings)
import VaporCoreBindings
#endif

/// spec[ref ui.query.one-socket+2]
/// One mount owns one reader. Stopping it wakes a pending nextMessage().
public protocol ScopedSessionsReading: AnyObject, Sendable {
    func nextMessage() async -> String?
    func currentMessage() -> String
    func page(offset: UInt16) -> Bool
    func locate(id: String, revision: String) -> Bool
    func stop()
}

public enum ScopedSessionsReaderError: Error {
    case unavailable
}

public enum ScopedSessionsReaders {
    /// Opens only the credential-bearing file emitted by `vapor sessions view create`.
    public static func local(profileURL: URL, mount: String) throws -> any ScopedSessionsReading {
        #if canImport(VaporCoreBindings) && canImport(Darwin)
        try Task.checkCancellation()
        let profile = try PrivateSessionsProfile.read(profileURL)
        try Task.checkCancellation()
        return try SessionsViewReader.open(endpoint: profile.endpoint, profileJson: profile.readerJSON, mount: mount)
        #else
        throw ScopedSessionsReaderError.unavailable
        #endif
    }

    public static func paired(locatorJSON: Data, deviceBearer: String, mount: String) throws -> any ScopedSessionsReading {
        #if canImport(VaporCoreBindings)
        try Task.checkCancellation()
        return try SessionsViewReader.openPaired(locatorJson: locatorJSON, deviceBearer: deviceBearer, mount: mount)
        #else
        throw ScopedSessionsReaderError.unavailable
        #endif
    }
}

#if canImport(VaporCoreBindings)
extension SessionsViewReader: ScopedSessionsReading {}
#endif

#if canImport(Darwin)
struct PrivateSessionsProfile {
    let endpoint: String
    let readerJSON: Data

    private struct Envelope: Decodable {
        struct Reader: Codable {
            let version: Int
            let host_id: String
            let grant_id: String
            let credential: String
        }
        let endpoint: String
        let reader: Reader
    }

    // spec[impl files.ingest.regular-only]
    static func read(_ url: URL) throws -> Self {
        let data = try ScopedSessionsFile.read(url, maximum: 8192, credential: true)
        // Foundation can round a fractional version to 1 before re-encoding the reader.
        guard PortableViewJSON.accepts(data, unsignedIntegersOnly: true),
              let shape = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(shape.keys) == ["endpoint", "reader"],
              let readerShape = shape["reader"] as? [String: Any],
              Set(readerShape.keys) == ["version", "host_id", "grant_id", "credential"],
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              envelope.reader.version == 1,
              let readerJSON = try? JSONEncoder().encode(envelope.reader), readerJSON.count <= 4096
        else { throw ScopedSessionsReaderError.unavailable }
        return Self(endpoint: envelope.endpoint, readerJSON: readerJSON)
    }
}

enum ScopedSessionsFile {
    static func read(_ url: URL, maximum: Int, credential: Bool) throws -> Data {
        guard url.isFileURL else { throw ScopedSessionsReaderError.unavailable }
        let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw ScopedSessionsReaderError.unavailable }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              !credential || (info.st_uid == geteuid() && info.st_mode & 0o077 == 0),
              (1...maximum).contains(Int(info.st_size)) else { throw ScopedSessionsReaderError.unavailable }

        var bytes = [UInt8](repeating: 0, count: maximum + 1)
        let count: Int = try bytes.withUnsafeMutableBytes { buffer in
            var used = 0
            while used < buffer.count {
                let n = Darwin.read(fd, buffer.baseAddress!.advanced(by: used), buffer.count - used)
                if n == 0 { break }
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw ScopedSessionsReaderError.unavailable }
                used += n
            }
            return used
        }
        var after = stat()
        guard count == info.st_size, fstat(fd, &after) == 0, after.st_size == info.st_size,
              after.st_uid == info.st_uid, after.st_mode == info.st_mode,
              after.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec, after.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec
        else { throw ScopedSessionsReaderError.unavailable }

        return Data(bytes.prefix(count))
    }
}
#endif
