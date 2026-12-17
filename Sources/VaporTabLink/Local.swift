// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if compiler(>=6.2) && canImport(Network) && canImport(CryptoKit)
import CryptoKit
import Foundation
import Network
import Security

/// A temporary, local-only path for sealed refresh requests. The paired relay
/// handles authorization, input, and the heartbeat throughout the view.
// spec[impl view.remote.stills-sealed]
@available(macOS 26, iOS 26, *)
extension TabStream {
    static let service = "_vapor-tab._tcp"
    static let maxReply = LocalPipe.limit
    // Packet header, sequence, fixed-size command, and authentication tag.
    static let requestBytes = Packet.request.header.count + 8 + 25 + 16

    fileprivate func parameters(loopback: Bool) throws -> NWParameters {
        try LocalTransport(name: name, key: key).parameters(loopback: loopback)
    }
}

/// Both nearby readers use local-only TLS. Each has its own service,
/// per-opening key schedule, frame format, and authorization.
struct LocalTransport {
    let name: String
    let key: SymmetricKey

    func parameters(loopback: Bool) throws -> NWParameters {
        // Apple TN3213 limits Network.framework TLS-PSK to TLS 1.2.
        // Remote relay connections keep their separate TLS 1.3 requirement.
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        guard let suite = tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_256_GCM_SHA384))
        else { throw TabLinkError.unavailable }
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_append_tls_ciphersuite(options, suite)
        sec_protocol_options_add_pre_shared_key(options,
            key.withUnsafeBytes { DispatchData(bytes: $0) as __DispatchData },
            Data(name.utf8).withUnsafeBytes { DispatchData(bytes: $0) as __DispatchData })
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.acceptLocalOnly = true
        parameters.preferNoProxies = true
        parameters.prohibitExpensivePaths = true
        parameters.prohibitConstrainedPaths = true
        parameters.prohibitedInterfaceTypes = [.cellular]
        if loopback { parameters.requiredInterfaceType = .loopback }
        return parameters
    }
}

/// Deadlines cancel the connection itself. A failed write can have reached
/// its peer, so neither side retries a record or changes carriers mid-request.
@MainActor
final class LocalPipe {
    nonisolated static let limit = 524_288
    private let connection: NWConnection
    private var timer: Task<Void, Never>?
    private(set) var ready = false
    private(set) var closed = false
    var onClose: (() -> Void)?

    init(_ connection: NWConnection) {
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, !self.closed else { return }
                switch state {
                case .ready: self.ready = true; self.deadline(.seconds(8))
                case .cancelled, .failed, .waiting(.tls): self.close()
                case .waiting where self.ready: self.close()
                default: break
                }
            }
        }
        deadline(.seconds(5))
        connection.start(queue: .main)
    }

    deinit { connection.cancel() }

    func close() {
        guard !closed else { return }
        ready = false
        closed = true
        timer?.cancel()
        connection.cancel()
        onClose?()
        onClose = nil
    }

    func deadline(_ delay: Duration) {
        timer?.cancel()
        timer = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            self?.close()
        }
    }

    func send(_ data: Data) async throws {
        guard ready, !Task.isCancelled else { throw TabLinkError.unavailable }
        try await withCheckedThrowingContinuation { (pending: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { pending.resume(throwing: error) }
                else { pending.resume() }
            })
        }
    }

    func read(_ length: Int) async throws -> Data {
        guard !closed, !Task.isCancelled, (1...LocalPipe.limit).contains(length)
        else { throw TabLinkError.invalid }
        let data: Data = try await withCheckedThrowingContinuation { pending in
            connection.receive(minimumIncompleteLength: length, maximumLength: length) { data, _, _, error in
                guard error == nil, let data, data.count == length else {
                    pending.resume(throwing: TabLinkError.unavailable)
                    return
                }
                pending.resume(returning: data)
            }
        }
        guard !closed, !Task.isCancelled else { throw TabLinkError.unavailable }
        return data
    }
}

@available(macOS 26, iOS 26, *)
@MainActor public final class TabLocalViewer {
    private let pipe: LocalPipe
    private var header: Task<Data, Error>?
    private var pending = false
    public var connected: Bool { pipe.ready }
    public var closed: Bool { pipe.closed }

    public convenience init(stream: TabStream) throws {
        try self.init(stream: stream, loopback: nil)
    }

    init(stream: TabStream, loopback: NWEndpoint.Port?) throws {
        let endpoint: NWEndpoint = if let loopback {
            .hostPort(host: "127.0.0.1", port: loopback)
        } else {
            .service(name: stream.name, type: TabStream.service, domain: "local.", interface: nil)
        }
        pipe = try LocalPipe(NWConnection(to: endpoint, using: stream.parameters(loopback: loopback != nil)))
        startHeaderRead()
    }

    isolated deinit { pipe.close() }

    public func close() { pipe.close() }

    /// A peer can close its send side while the connection state stays ready.
    /// Keep one header read outstanding so the next refresh can use the relay
    /// before committing a request. A failure mid-request ends the view.
    private func startHeaderRead() {
        header = Task { [weak self, pipe] in
            do {
                let bytes = try await pipe.read(4)
                guard self?.pending == true else { throw TabLinkError.invalid }
                return bytes
            } catch {
                pipe.close()
                throw error
            }
        }
    }

    /// The connection deadline also covers a service that cannot be resolved.
    public func waitForConnection() async throws -> Bool {
        while !connected && !closed {
            try await Task.sleep(for: .milliseconds(25))
        }
        return connected
    }

    public func update(_ request: Data) async throws -> Data {
        guard connected, !pending, let header, request.count == TabStream.requestBytes
        else { throw TabLinkError.invalid }
        pending = true
        defer { pending = false }
        pipe.deadline(.seconds(3))
        do {
            try await pipe.send(request)
            var size = Reader(try await header.value)
            let data = try await pipe.read(Int(size.number(UInt32.self)))
            pipe.deadline(.seconds(8))
            startHeaderRead()
            return data
        } catch {
            close()
            throw error
        }
    }
}

@available(macOS 26, iOS 26, *)
@MainActor public final class TabLocalHost {
    public typealias Receive = @MainActor @Sendable (Data) async throws -> Data
    private let listener: NWListener
    private var pipes: [LocalPipe] = []
    private var expiry: Task<Void, Never>?
    private var closed = false
    var port: NWEndpoint.Port? { listener.port == .any ? nil : listener.port }

    public convenience init(stream: TabStream, receive: @escaping Receive) throws {
        try self.init(stream: stream, loopback: false, receive: receive)
    }

    init(stream: TabStream, loopback: Bool, receive: @escaping Receive) throws {
        let parameters = try stream.parameters(loopback: loopback)
        if loopback { parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any) }
        listener = try NWListener(using: parameters)
        if !loopback {
            listener.service = NWListener.Service(name: stream.name, type: TabStream.service, domain: "local.")
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in
                guard let self, !self.closed, self.pipes.count < 2 else { connection.cancel(); return }
                let pipe = LocalPipe(connection)
                self.pipes.append(pipe)
                pipe.onClose = { [weak self] in self?.pipes.removeAll { $0.closed } }
                do {
                    while !pipe.closed {
                        let request = try await pipe.read(TabStream.requestBytes)
                        guard !self.closed else { break }
                        self.listener.cancel()
                        self.expiry?.cancel()
                        pipe.deadline(.seconds(3))
                        let reply = try await receive(request)
                        guard !self.closed, (1...TabStream.maxReply).contains(reply.count) else { break }
                        try await pipe.send(bytes(UInt32(reply.count)) + reply)
                        pipe.deadline(.seconds(8))
                    }
                } catch { /* Disconnect. The caller decides when to reopen. */ }
                pipe.close()
            }
        }
        listener.start(queue: .main)
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            self?.close()
        }
    }

    deinit { listener.cancel() }

    public func close() {
        closed = true
        expiry?.cancel()
        listener.cancel()
        for pipe in pipes { pipe.close() }
        pipes.removeAll()
    }
}
#endif
