// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

#if compiler(>=6.2) && canImport(CryptoKit)
/// A failed exchange ends that attempt. The caller must discard outstanding input.
public enum TabLinkError: Error, Sendable {
    case invalid, unauthorized, expired, unavailable
}
#endif

#if compiler(>=6.2) && canImport(Network) && canImport(CryptoKit)
import CryptoKit
import Foundation
import Network
import Security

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
#endif
