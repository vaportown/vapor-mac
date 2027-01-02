// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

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
