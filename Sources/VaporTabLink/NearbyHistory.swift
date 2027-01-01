// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

#if compiler(>=6.2) && canImport(Network) && canImport(CryptoKit)
import CryptoKit
import Foundation
import Network

/// One code authorizes one temporary, read-only stream. Both apps independently
/// derive the binding from the signed-in account and the live session. Neither
/// the QR nor the Bonjour advertisement exposes any of those fields.
struct HistoryInvitation {
    enum Mode: UInt8 {
        case summaries = 1, turnPNG = 2, turnReply = 3, tabLayout = 4
        var prefix: String { "vapor-history-v\(rawValue):" }
        var domain: String {
            switch self {
            case .summaries: "history-v1"
            case .turnPNG: "history-v2-turn-png"
            case .turnReply: "history-v3-turn-reply"
            // Older peers use this wire domain for tab codes.
            case .tabLayout: "history-v4-app-design"
            }
        }
        var singleTurn: Bool { self != .summaries }
    }
    static let service = "_vapor-reads._tcp"
    let mode: Mode
    private let secret: SymmetricKey
    private let binding: Data
    let expires: UInt64
    let transport: LocalTransport

    init(binding: Data, now: Date, code: String? = nil, mode: Mode = .summaries) throws {
        guard binding.count == 32 else { throw TabLinkError.invalid }
        self.mode = mode
        if let code {
            guard code.utf8.count <= 128, code.hasPrefix(mode.prefix),
                  let bytes = Data(base64Encoded: String(code.dropFirst(mode.prefix.count))),
                  bytes.count == 40, code == mode.prefix + bytes.base64EncodedString()
            else { throw TabLinkError.invalid }
            var reader = Reader(bytes)
            expires = try reader.number(UInt64.self)
            try LinkClock.viewer.check(expiry: expires, lifetimeMS: 120_000, now: now)
            secret = SymmetricKey(data: try reader.take(32))
        } else {
            expires = try milliseconds(now) + 120_000
            secret = SymmetricKey(size: .bits256)
        }
        self.binding = transcript(mode.domain, bytes(expires), binding)
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, info: self.binding, outputByteCount: 32)
        let name = key.withUnsafeBytes { digest(Data($0)) }.prefix(16).map { String(format: "%02x", $0) }.joined()
        transport = LocalTransport(name: name, key: key)
    }

    var code: String {
        mode.prefix + (bytes(expires) + secret.withUnsafeBytes { Data($0) }).base64EncodedString()
    }

    /// The image visit never extends the scan deadline. A late scan leaves
    /// less time for the one approved transfer.
    func remaining(_ clock: LinkClock, now: Date = Date()) throws -> Duration {
        try clock.check(expiry: expires, lifetimeMS: 120_000, now: now)
        // Clock skew may admit a code on a slow phone, but it must never
        // extend the lifetime of the local preview beyond two minutes.
        return .milliseconds(Int64(min(120_000, expires - (try milliseconds(now)))))
    }

    func keys(challenge: Data) -> (request: RecordKey, reply: RecordKey) {
        (RecordKey(secret: secret, salt: challenge, purpose: "history-expand", binding: binding),
         RecordKey(secret: secret, salt: challenge, purpose: "history-page", binding: binding))
    }
}

@MainActor public final class NearbyHistoryHost {
    public typealias Read = @MainActor @Sendable (Int?) async throws -> Data
    public private(set) var code: String?
    private let listener: NWListener
    private var pipe: LocalPipe?
    private var expiry: Task<Void, Never>?
    private var worker: Task<Void, Never>?
    private var closed = false
    public var onOpen: (() -> Void)?
    public var onClose: (() -> Void)?
    var port: NWEndpoint.Port? { listener.port == .any ? nil : listener.port }

    public convenience init(binding: Data, read: @escaping Read) throws {
        try self.init(binding: binding, loopback: false, read: read)
    }

    public convenience init(turnPNGBinding binding: Data, onClose: @escaping () -> Void, read: @escaping Read) throws {
        try self.init(binding: binding, loopback: false, mode: .turnPNG, read: read)
        self.onClose = onClose
    }

    public convenience init(turnReplyBinding binding: Data, onClose: @escaping () -> Void, read: @escaping Read) throws {
        try self.init(binding: binding, loopback: false, mode: .turnReply, read: read)
        self.onClose = onClose
    }

    public convenience init(tabLayoutBinding binding: Data, onClose: @escaping () -> Void, read: @escaping Read) throws {
        try self.init(binding: binding, loopback: false, mode: .tabLayout, read: read)
        self.onClose = onClose
    }

    init(binding: Data, loopback: Bool, mode: HistoryInvitation.Mode = .summaries,
         issued: Date = Date(), read: @escaping Read) throws {
        let grant = try HistoryInvitation(binding: binding, now: issued, mode: mode)
        let lifetime = mode.singleTurn ? try grant.remaining(.host) : .seconds(120)
        code = grant.code
        let parameters = try grant.transport.parameters(loopback: loopback)
        if loopback { parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any) }
        listener = try NWListener(using: parameters)
        if !loopback {
            listener.service = NWListener.Service(name: grant.transport.name, type: HistoryInvitation.service, domain: "local.")
        }
        listener.stateUpdateHandler = { [weak self] state in
            if case .failed = state { Task { @MainActor in self?.close() } }
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard let self, !self.closed, self.pipe == nil else { connection.cancel(); return }
                let pipe = LocalPipe(connection)
                self.pipe = pipe
                self.listener.cancel()
                pipe.onClose = { [weak self] in self?.close() }
                self.worker = Task { [weak self] in
                    var next: Task<Data, Error>?
                    defer {
                        next?.cancel()
                        pipe.close()
                    }
                    do {
                        let hello = try await pipe.read(1)
                        guard hello == Data([mode.rawValue]) else { return }
                        let challenge = random32()
                        try await pipe.send(challenge)
                        let keys = grant.keys(challenge: challenge)
                        for sequence in UInt64(1)...600 {
                            let packet: Data
                            if let next { packet = try await next.value }
                            else { packet = try await pipe.read(28) }
                            var frame = Reader(packet)
                            var query = Reader(try keys.request.open(&frame, sequence: sequence, header: Data(), limit: 4))
                            let first = try query.number(UInt32.self)
                            guard mode != .tabLayout || first == 0 else { return }
                            if sequence == 1 {
                                guard mode == .summaries || first == 0 else { return }
                                try LinkClock.host.check(expiry: grant.expires, lifetimeMS: 120_000, now: Date())
                                self?.opened(mode)
                            }
                            guard self?.closed == false else { return }
                            if mode.singleTurn {
                                _ = try grant.remaining(.host)
                                // A cancelled tap closes the phone's socket. Read ahead one
                                // sealed request so EOF cancels a suspended local read.
                                next = Task {
                                    do { return try await pipe.read(28) }
                                    catch { pipe.close(); throw error }
                                }
                            }
                            pipe.deadline(.seconds(12))
                            let data = try await read(first == 0 ? nil : Int(first))
                            guard self?.closed == false, !Task.isCancelled, data.count <= LocalPipe.limit - 24 else { return }
                            if mode.singleTurn { _ = try grant.remaining(.host) }
                            let reply = try keys.reply.seal(data, sequence: sequence, header: Data())
                            try await pipe.send(bytes(UInt32(reply.count)) + reply)
                            pipe.deadline(.seconds(12))
                            try await Task.sleep(for: .milliseconds(500))
                        }
                    } catch { /* A failed read ends the grant. */ }
                }
            }
        }
        listener.start(queue: .main)
        expire(in: lifetime)
    }

    isolated deinit { close() }

    private func opened(_ mode: HistoryInvitation.Mode) {
        guard !closed else { return }
        code = nil
        if mode == .summaries { expire(in: .seconds(600)) }
        onOpen?()
    }

    private func expire(in time: Duration) {
        expiry?.cancel()
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: time) } catch { return }
            self?.close()
        }
    }

    public func close() {
        guard !closed else { return }
        closed = true
        code = nil
        expiry?.cancel()
        worker?.cancel()
        listener.cancel()
        pipe?.close()
        onClose?()
        onClose = nil
        onOpen = nil
    }
}

/// spec[impl digest.sealed+2] spec[impl session.live.revocation]
/// Read the next header even while idle so revocation withdraws the page
/// without waiting for another user action or refresh.
@MainActor public final class NearbyHistoryViewer {
    private let pipe: LocalPipe
    private let grant: HistoryInvitation
    private var keys: (request: RecordKey, reply: RecordKey)?
    private var sequence: UInt64 = 0
    private var reading = false
    private var header: Task<Data, Error>?
    private var expiry: Task<Void, Never>?
    public var onClose: (() -> Void)? {
        get { pipe.onClose }
        set { pipe.onClose = newValue }
    }

    public convenience init(binding: Data, code: String) throws {
        try self.init(binding: binding, code: code, loopback: nil)
    }

    public convenience init(turnPNGBinding binding: Data, code: String, onClose: @escaping () -> Void) throws {
        try self.init(binding: binding, code: code, loopback: nil, mode: .turnPNG)
        self.onClose = onClose
    }

    public convenience init(turnReplyBinding binding: Data, code: String, onClose: @escaping () -> Void) throws {
        try self.init(binding: binding, code: code, loopback: nil, mode: .turnReply)
        self.onClose = onClose
    }

    public convenience init(tabLayoutBinding binding: Data, code: String, onClose: @escaping () -> Void) throws {
        try self.init(binding: binding, code: code, loopback: nil, mode: .tabLayout)
        self.onClose = onClose
    }

    init(binding: Data, code: String, loopback: NWEndpoint.Port?, mode: HistoryInvitation.Mode = .summaries) throws {
        grant = try HistoryInvitation(binding: binding, now: Date(), code: code, mode: mode)
        let endpoint: NWEndpoint = if let loopback {
            .hostPort(host: "127.0.0.1", port: loopback)
        } else {
            .service(name: grant.transport.name, type: HistoryInvitation.service, domain: "local.", interface: nil)
        }
        pipe = try LocalPipe(NWConnection(to: endpoint, using: grant.transport.parameters(loopback: loopback != nil)))
        if mode.singleTurn {
            let duration = try grant.remaining(.viewer)
            expiry = Task { [weak pipe] in
                do { try await Task.sleep(for: duration) } catch { return }
                pipe?.close()
            }
        }
    }

    isolated deinit { close() }

    public func close() {
        expiry?.cancel()
        header?.cancel()
        pipe.close()
    }

    public func update(expand: Int?) async throws -> Data {
        if grant.mode.singleTurn {
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await exchange(expand)
            } onCancel: { [weak self] in
                Task { @MainActor in self?.close() }
            }
        }
        return try await exchange(expand)
    }

    private func exchange(_ expand: Int?) async throws -> Data {
        guard !reading, !pipe.closed, sequence < 600, let first = UInt32(exactly: expand ?? 0),
              first > 0 || expand == nil else { throw TabLinkError.invalid }
        reading = true
        defer { reading = false }
        do {
            if keys == nil {
                while !pipe.ready && !pipe.closed { try await Task.sleep(for: .milliseconds(25)) }
                try await pipe.send(Data([grant.mode.rawValue]))
                keys = grant.keys(challenge: try await pipe.read(32))
            }
            guard let keys else { throw TabLinkError.unavailable }
            if grant.mode.singleTurn { _ = try grant.remaining(.viewer) }
            pipe.deadline(.seconds(12))
            sequence += 1
            try await pipe.send(keys.request.seal(bytes(first), sequence: sequence, header: Data()))
            let length: Data
            if let header { length = try await header.value }
            else { length = try await pipe.read(4) }
            var size = Reader(length)
            var frame = Reader(try await pipe.read(Int(size.number(UInt32.self))))
            let data = try keys.reply.open(&frame, sequence: sequence, header: Data(), limit: LocalPipe.limit - 24)
            if grant.mode.singleTurn {
                try Task.checkCancellation()
                guard !pipe.closed else { throw TabLinkError.unavailable }
                _ = try grant.remaining(.viewer)
            }
            pipe.deadline(.seconds(12))
            header = Task { [weak self, pipe] in
                do {
                    let bytes = try await pipe.read(4)
                    guard self?.reading == true else { throw TabLinkError.invalid }
                    return bytes
                } catch {
                    pipe.close()
                    throw error
                }
            }
            return data
        } catch {
            pipe.close()
            throw error
        }
    }
}
#endif
