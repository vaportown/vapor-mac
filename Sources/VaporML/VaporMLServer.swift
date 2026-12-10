// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import Foundation
import Darwin
import VaporMacCore

/// Local Unix domain socket at `~/.local/state/vapor/ml.sock`
/// serving `/v1/ml/{transcribe,embed,decide,complete,icon}` so `vapord` and `vapor-tui` share the exact
/// same warm ANE/Metal models loaded in `Vapor.app`.
public final class VaporMLServer: @unchecked Sendable {
    public static let shared = VaporMLServer()

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "town.vapor.ml.server", qos: .userInitiated)
    private var listener: DispatchSourceRead?
    private let availableConnections = DispatchSemaphore(value: 8)
    private let store: ModelArtifactStore
    private let router: LocalLLMRouter
    private let transcriber: (any TranscriberBackend)?

    private var socketPath: String?
    public var activeSocketPath: String? { lock.withLock { socketPath } }

    public init(
        store: ModelArtifactStore = .shared,
        router: LocalLLMRouter = .shared,
        transcriber: (any TranscriberBackend)? = nil
    ) {
        self.store = store
        self.router = router
        self.transcriber = transcriber
    }

    public static func defaultSocketPath() -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home
            .appendingPathComponent(".local/state/vapor/ml.sock")
            .path
    }

    /// Starts the Unix Domain Socket listener at `socketPath` (default `~/.local/state/vapor/ml.sock`).
    public func startUnixSocket(path: String = VaporMLServer.defaultSocketPath()) throws {
        lock.lock()
        defer { lock.unlock() }
        guard listener == nil else { return }
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
        var parent = stat()
        guard lstat(directory.path, &parent) == 0, parent.st_mode & S_IFMT == S_IFDIR,
              parent.st_uid == getuid(), parent.st_mode & 0o022 == 0 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        // All app processes serialize socket creation and removal, including recovery after a crash.
        let lease = Darwin.open(path + ".lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lease >= 0 else { throw Self.systemError() }
        guard flock(lease, LOCK_EX | LOCK_NB) == 0 else { close(lease); throw CocoaError(.fileWriteFileExists) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var bound = false
        var started = false
        defer {
            if !started {
                if bound { unlink(path) }
                if fd >= 0 { close(fd) }
                close(lease)
            }
        }
        guard fd >= 0 else { throw Self.systemError() }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        let bytes = Array(path.utf8CString)
        guard bytes.count <= capacity else { throw POSIXError(.ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) }) }
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        address.sun_len = UInt8(length)
        try withUnsafePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                var existing = stat()
                if lstat(path, &existing) == 0 {
                    guard existing.st_mode & S_IFMT == S_IFSOCK, existing.st_uid == getuid() else {
                        throw CocoaError(.fileWriteFileExists)
                    }
                    let probe = socket(AF_UNIX, SOCK_STREAM, 0)
                    guard probe >= 0 else { throw Self.systemError() }
                    defer { close(probe) }
                    guard connect(probe, sa, length) < 0, errno == ECONNREFUSED else {
                        throw CocoaError(.fileWriteFileExists)
                    }
                    guard unlink(path) == 0 else { throw Self.systemError() }
                } else if errno != ENOENT { throw Self.systemError() }
                guard bind(fd, sa, length) == 0 else { throw Self.systemError() }
                bound = true
            }
        }
        guard chmod(path, 0o600) == 0, listen(fd, 8) == 0,
              fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            throw Self.systemError()
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptClients(fd) }
        source.setCancelHandler { close(fd); unlink(path); close(lease) }
        listener = source
        socketPath = path
        started = true
        source.resume()
    }

    public func stop() {
        lock.withLock {
            listener?.cancel()
            listener = nil
            socketPath = nil
        }
        // Let the source close its old descriptor before a restart acquires the lease.
        queue.sync {}
    }

    private static func systemError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    // MARK: - Pure HTTP Route Dispatcher (Directly Unit-Testable)

    public func dispatchHTTP(method: String, path: String, body: Data) async -> (status: Int, contentType: String, data: Data) {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let cleanPath = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path

        do {
            switch (method.uppercased(), cleanPath) {
            case ("GET", "/v1/health"):
                let out = try encoder.encode(HealthResponse(status: "ok", version: VaporMacVersion.current))
                return (200, "application/json", out)

            case ("POST", "/v1/ml/transcribe"):
                let req = try decoder.decode(MLTranscribeRequest.self, from: body)
                let start = ContinuousClock.now
                guard req.sampleRateHz == 16_000, let rawBytes = Data(base64Encoded: req.pcmBase64),
                      !rawBytes.isEmpty, rawBytes.count.isMultiple(of: 4), rawBytes.count <= 16_000 * 4 * 60 else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                let floatCount = rawBytes.count / MemoryLayout<Float>.size
                var samples = [Float](repeating: 0, count: floatCount)
                if floatCount > 0 {
                    _ = samples.withUnsafeMutableBytes { dst in
                        rawBytes.copyBytes(to: dst)
                    }
                }
                guard samples.allSatisfy(\.isFinite) else { throw CocoaError(.fileReadCorruptFile) }
                let transcriber = transcriber ?? NativeSpeechBackend.current(in: store)
                let text: String
                var previewQuality: Bool?
                var words: [SpokenWord]?
                if req.partialPreview {
                    guard req.wordTimings != true else { throw CocoaError(.fileReadCorruptFile) }
                    let preview = try await transcriber.preview(samples16kHz: samples)
                    text = preview.text
                    previewQuality = preview.isFinalQuality
                } else if req.wordTimings == true {
                    let segment = try await transcriber.transcribe(segment: samples)
                    text = segment.text
                    words = segment.words
                } else {
                    text = try await transcriber.transcribe(samples16kHz: samples, isPartial: false)
                }
                let elapsed = ContinuousClock.now - start
                let ms = Double(elapsed.components.seconds) * 1_000.0
                    + Double(elapsed.components.attoseconds) / 1_000_000_000_000_000.0
                let resp = MLTranscribeResponse(
                    text: text,
                    isFinal: !req.partialPreview,
                    modelId: transcriber.modelId,
                    attribution: transcriber.attribution,
                    latencyMs: ms,
                    previewIsFinalQuality: previewQuality,
                    words: words
                )
                return (200, "application/json", try encoder.encode(resp))

            case ("POST", "/v1/ml/embed"):
                let req = try decoder.decode(MLEmbedRequest.self, from: body)
                let resp = try await router.embed(req)
                return (200, "application/json", try encoder.encode(resp))

            case ("POST", "/v1/ml/decide"):
                let req = try decoder.decode(MLDecideRequest.self, from: body)
                let resp = try await router.decide(req)
                return (200, "application/json", try encoder.encode(resp))

            case ("POST", "/v1/ml/complete"):
                let req = try decoder.decode(MLCompleteRequest.self, from: body)
                let resp = try await router.complete(req)
                return (200, "application/json", try encoder.encode(resp))

            case ("POST", "/v1/ml/icon"):
                let req = try decoder.decode(MLIconRequest.self, from: body)
                let resp = try LocalIconGenerator.response(req, store: store)
                return (200, "application/json", try encoder.encode(resp))

            default:
                if method.uppercased() == "GET", cleanPath.hasPrefix("/v1/blobs/") {
                    let sha = String(cleanPath.dropFirst("/v1/blobs/".count))
                    if let data = store.loadBlob(sha256: sha) {
                        return (200, "image/png", data)
                    }
                    return (404, "application/json", Data(#"{"error":"blob not found"}"#.utf8))
                }
                return (404, "application/json", Data(#"{"error":"not found"}"#.utf8))
            }
        } catch {
            let msg = (try? JSONSerialization.data(withJSONObject: ["error": error.localizedDescription]))
                ?? Data(#"{"error":"bad request"}"#.utf8)
            let status: Int
            if let transport = error as? URLError {
                switch transport.code {
                case .badURL, .cannotDecodeContentData: status = 400
                case .dataLengthExceedsMaximum: status = 413
                default: status = 503
                }
            } else if error is ModelArtifactStore.ArtifactError || error is ModelStoreError {
                status = 503
            } else {
                status = 400
            }
            return (status, "application/json", msg)
        }
    }

    private func acceptClients(_ listener: Int32) {
        while true {
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { return }
            var uid: uid_t = 0
            var gid: gid_t = 0
            guard getpeereid(fd, &uid, &gid) == 0, uid == getuid(),
                  availableConnections.wait(timeout: .now()) == .success else { close(fd); continue }
            Task.detached(priority: .utility) { [self] in
                defer { close(fd); availableConnections.signal() }
                var timeout = timeval(tv_sec: 5, tv_usec: 0)
                var enabled: Int32 = 1
                guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, 0) == 0,
                      setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
                      setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
                      setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0,
                      let request = Self.readRequest(fd) else { return }
                let response = await dispatchHTTP(method: request.method, path: request.path, body: request.body)
                var wire = Data("HTTP/1.1 \(response.status) \(HTTPURLResponse.localizedString(forStatusCode: response.status))\r\nContent-Type: \(response.contentType)\r\nContent-Length: \(response.data.count)\r\nConnection: close\r\n\r\n".utf8)
                wire.append(response.data)
                wire.withUnsafeBytes { buffer in
                    guard let base = buffer.baseAddress else { return }
                    var sent = 0
                    while sent < buffer.count {
                        let n = Darwin.write(fd, base.advanced(by: sent), buffer.count - sent)
                        if n < 0 && errno == EINTR { continue }
                        guard n > 0 else { return }
                        sent += n
                    }
                }
            }
        }
    }

    private static func readRequest(_ fd: Int32) -> (method: String, path: String, body: Data)? {
        var accumulated = Data()
        var chunk = [UInt8](repeating: 0, count: 16_384)
        let delimiter = Data("\r\n\r\n".utf8)
        func receive() -> Bool {
            var count: Int
            repeat { count = read(fd, &chunk, chunk.count) } while count < 0 && errno == EINTR
            guard count > 0 else { return false }
            accumulated.append(contentsOf: chunk.prefix(count))
            return true
        }
        while accumulated.range(of: delimiter) == nil {
            guard accumulated.count < 16_384, receive() else { return nil }
        }
        guard let range = accumulated.range(of: delimiter), range.lowerBound <= 16_384,
              let header = String(data: accumulated[..<range.lowerBound], encoding: .utf8) else { return nil }
        let lines = header.components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ")
        guard parts.count == 3, parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0" else { return nil }
        var length: Int?
        for line in lines.dropFirst() {
            let pair = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { return nil }
            switch pair[0].lowercased() {
            case "content-length":
                guard length == nil, let size = Int(pair[1].trimmingCharacters(in: .whitespaces)),
                      (0...16 * 1_024 * 1_024).contains(size) else { return nil }
                length = size
            case "transfer-encoding": return nil
            default: break
            }
        }
        let end = range.upperBound + (length ?? 0)
        while accumulated.count < end { guard receive() else { return nil } }
        return (String(parts[0]), String(parts[1]), accumulated.subdata(in: range.upperBound..<end))
    }
}
#endif
