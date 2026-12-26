// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if compiler(>=6.2) && canImport(Network) && canImport(CryptoKit)
import CryptoKit
import Foundation
import Network
import Security

/// One QR per opening. The advertised name is public. The QR also holds a
/// random TLS key which stays in memory on the two devices.
private struct PhoneLink {
    static let service = "_vapor-phone._tcp"
    static let prefix = "vapor-sessions-1."
    let transport: LocalTransport

    init() {
        transport = LocalTransport(name: UUID().uuidString, key: SymmetricKey(size: .bits256))
    }

    var code: String {
        let key = transport.key.withUnsafeBytes { Data($0).base64EncodedString() }
        return Self.prefix + transport.name + "." + key
    }

    init(_ code: String) throws {
        guard code.utf8.count <= 128, code.hasPrefix(Self.prefix) else { throw TabLinkError.invalid }
        let fields = code.dropFirst(Self.prefix.count).split(separator: ".", omittingEmptySubsequences: false)
        guard fields.count == 2, let name = UUID(uuidString: String(fields[0])),
              let key = Data(base64Encoded: String(fields[1])), key.count == 32 else { throw TabLinkError.invalid }
        transport = LocalTransport(name: name.uuidString, key: SymmetricKey(data: key))
        guard self.code == code else { throw TabLinkError.invalid }
    }

    func parameters() throws -> NWParameters {
        let parameters = try transport.parameters(loopback: false)
        guard let tls = parameters.defaultProtocolStack.applicationProtocols.first as? NWProtocolTLS.Options
        else { throw TabLinkError.unavailable }
        sec_protocol_options_set_max_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        return parameters
    }

    struct Envelope: Codable {
        let device: Data
        let request: PhoneSessions.Request
    }

    static func number(_ device: Data) -> String {
        device.prefix(4).map { String(format: "%02X", $0) }.joined()
    }

    @MainActor static func write(_ payload: Data, limit: Int, to pipe: LocalPipe) async throws {
        guard (1...limit).contains(payload.count) else { throw TabLinkError.invalid }
        var length = UInt32(payload.count).bigEndian
        let frame = withUnsafeBytes(of: &length) { Data($0) } + payload
        try await pipe.send(frame)
    }

    @MainActor static func read(limit: Int, from pipe: LocalPipe) async throws -> Data {
        let header = try await pipe.read(4)
        let length = Int(header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
        guard (1...limit).contains(length) else { throw TabLinkError.invalid }
        var result = Data()
        while result.count < length {
            result += try await pipe.read(min(LocalPipe.limit, length - result.count))
        }
        return result
    }

    @MainActor static func authenticate(_ connection: NWConnection) async throws -> LocalPipe {
        let pipe = LocalPipe(connection)
        do {
            while !pipe.ready && !pipe.closed { try await Task.sleep(for: .milliseconds(25)) }
            guard pipe.ready, let metadata = connection.metadata(definition: NWProtocolTLS.definition)
                as? NWProtocolTLS.Metadata,
                sec_protocol_metadata_get_negotiated_tls_ciphersuite(metadata.securityProtocolMetadata).rawValue
                    == UInt16(TLS_PSK_WITH_AES_256_GCM_SHA384) else { throw TabLinkError.unauthorized }
            pipe.deadline(.seconds(25))
            return pipe
        } catch {
            pipe.close()
            throw error
        }
    }
}

extension PhoneSessions {
    @MainActor public final class Phone {
        private let link: PhoneLink
        private let device = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        private var connections: [UUID: NWConnection] = [:]
        private var closed = false
        public var number: String { PhoneLink.number(device) }

        public init(code: String) throws { link = try PhoneLink(code) }

        public func close() {
            closed = true
            for connection in connections.values { connection.cancel() }
            connections.removeAll()
        }

        public func request(_ request: Request) async throws -> Response {
            guard !closed else { throw Failure.offline }
            let endpoint = NWEndpoint.service(name: link.transport.name, type: PhoneLink.service, domain: "local.", interface: nil)
            let connection = NWConnection(to: endpoint, using: try link.parameters())
            let id = UUID()
            connections[id] = connection
            defer { connections[id] = nil }
            return try await withTaskCancellationHandler {
                let pipe = try await PhoneLink.authenticate(connection)
                defer { pipe.close() }
                try Task.checkCancellation()
                let data = try JSONEncoder().encode(PhoneLink.Envelope(device: device, request: request))
                try await PhoneLink.write(data, limit: 8192, to: pipe)
                let answer = try await PhoneLink.read(limit: 8 * 1024 * 1024, from: pipe)
                return try JSONDecoder().decode(Response.self, from: answer)
            } onCancel: { connection.cancel() }
        }
    }

    /// Nothing except a pending approval can leave the Mac until its owner
    /// accepts the number shown on the scanning phone. Stop revokes every pipe.
    @MainActor public final class Mac {
        private let link = PhoneLink()
        private let listener: NWListener
        private var connections: [UUID: NWConnection] = [:]
        private var pending: Data?
        private var accepted: Data?
        private var closed = false
        private var expiry: Task<Void, Never>?
        private var end = ContinuousClock.now.advanced(by: .seconds(180))
        public var code: String? { pending == nil && accepted == nil && !closed ? link.code : nil }
        public var number: String? { pending.map(PhoneLink.number) }
        public var connected: Bool { accepted != nil && !closed }
        public var onChange: (@MainActor () -> Void)?
        public var onStop: (@MainActor () -> Void)?

        public init(receive: @escaping @MainActor (Request) async throws -> Response) throws {
            listener = try NWListener(using: link.parameters())
            listener.service = .init(name: link.transport.name, type: PhoneLink.service)
            listener.stateUpdateHandler = { [weak self] state in
                if case .failed = state { Task { @MainActor in self?.close() } }
            }
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in
                    guard let self, self.open, self.connections.count < 4 else { connection.cancel(); return }
                    let id = UUID()
                    self.connections[id] = connection
                    defer { self.connections[id] = nil }
                    do {
                        let pipe = try await PhoneLink.authenticate(connection)
                        defer { pipe.close() }
                        let bytes = try await PhoneLink.read(limit: 8192, from: pipe)
                        let envelope = try JSONDecoder().decode(PhoneLink.Envelope.self, from: bytes)
                        guard self.open, envelope.device.count == 32 else { return }
                        let reply: Response
                        if self.accepted == envelope.device {
                            reply = (try? await receive(envelope.request)) ?? .unavailable
                        } else {
                            if self.accepted == nil && self.pending == nil {
                                self.pending = envelope.device
                                self.onChange?()
                            }
                            reply = .unavailable
                        }
                        guard self.open else { return }
                        try await PhoneLink.write(JSONEncoder().encode(reply), limit: 8 * 1024 * 1024, to: pipe)
                    } catch { connection.cancel() }
                }
            }
            listener.start(queue: .main)
            scheduleExpiry()
        }

        private var open: Bool { !closed && ContinuousClock.now < end }

        public func accept() {
            guard open, let pending, accepted == nil else { return }
            accepted = pending
            self.pending = nil
            end = .now.advanced(by: .seconds(8 * 3600))
            scheduleExpiry()
            onChange?()
        }

        private func scheduleExpiry() {
            expiry?.cancel()
            expiry = Task { [weak self, end] in
                do { try await Task.sleep(until: end, clock: .continuous) } catch { return }
                self?.close()
            }
        }

        public func close() {
            guard !closed else { return }
            closed = true
            expiry?.cancel()
            listener.cancel()
            for connection in connections.values { connection.cancel() }
            connections.removeAll()
            pending = nil
            accepted = nil
            onStop?()
        }

        isolated deinit { close() }
    }
}
#endif
