// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if compiler(>=6.2) && canImport(Network) && canImport(CryptoKit)
import CryptoKit
import Foundation
import Network

/// Keep the same local service and transport, with separate codes and key
/// derivation for interval edits and the selected session's Mission.
package enum ReviewPurpose: String {
    case schedule = "schedule-v1"
    case sessionMission = "session-mission-v1"

    package var prefix: String { "vapor-" + rawValue + ":" }
}

/// A code contains only a secret and expiry. The two peers independently
/// supply the signed-in account and exact subject binding.
// spec[impl mission.edit.chat] spec[impl mission.edit.proposal]
struct ScheduleInvitation {
    static let service = "_vapor-edit._tcp"
    static let prefix = ReviewPurpose.schedule.prefix
    private let purpose: ReviewPurpose
    private let secret: SymmetricKey
    private let context: Data
    private let clock: LinkClock
    private let expires: UInt64
    let transport: LocalTransport

    init(binding: Data, code: String? = nil, purpose: ReviewPurpose = .schedule, now: Date = Date()) throws {
        guard binding.count == 32 else { throw TabLinkError.invalid }
        self.purpose = purpose
        if let code {
            guard code.utf8.count < 128, code.hasPrefix(purpose.prefix),
                  let data = Data(base64Encoded: String(code.dropFirst(purpose.prefix.count))),
                  data.count == 40, purpose.prefix + data.base64EncodedString() == code
            else { throw TabLinkError.invalid }
            var reader = Reader(data)
            expires = try reader.number(UInt64.self)
            secret = SymmetricKey(data: try reader.take(32))
            clock = .viewer
        } else {
            expires = try milliseconds(now) + 120_000
            secret = SymmetricKey(size: .bits256)
            clock = .host
        }
        try clock.check(expiry: expires, lifetimeMS: 120_000, now: now)
        context = transcript(purpose.rawValue, bytes(expires), binding)
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, info: context, outputByteCount: 32)
        let name = key.withUnsafeBytes { digest(Data($0)) }.prefix(16).map { String(format: "%02x", $0) }.joined()
        transport = LocalTransport(name: name, key: key)
    }

    var code: String {
        purpose.prefix + (bytes(expires) + secret.withUnsafeBytes { Data($0) }).base64EncodedString()
    }

    /// Two minutes to pair, at most five minutes in total including both
    /// people checking the proposed schedule and the metered preview.
    func remaining(paired: Bool, now: Date = Date()) throws -> Duration {
        let extra: UInt64 = paired ? 180_000 : 0
        let end = expires + extra
        try clock.check(expiry: end, lifetimeMS: 120_000 + extra, now: now)
        return .milliseconds(Int64(min(120_000 + extra, end - (try milliseconds(now)))))
    }

    func keys(_ challenge: Data) -> ScheduleKeys {
        ScheduleKeys(request: RecordKey(secret: secret, salt: challenge, purpose: "schedule-request", binding: context),
                     reply: RecordKey(secret: secret, salt: challenge, purpose: "schedule-reply", binding: context),
                     peer: digest(transcript("schedule-peer", context, challenge, secret.withUnsafeBytes { Data($0) })))
    }
}

package enum ScheduleStep: UInt64 { case preview = 1, confirm = 2 }

struct ScheduleKeys {
    let request: RecordKey
    let reply: RecordKey
    let peer: Data

    /// Both devices show the same short comparison code for this encrypted
    /// connection and this particular request, before the Mac spends any fuel.
    func match(_ request: Data) -> String {
        digest(transcript("schedule-match", peer, request)).prefix(4)
            .map { String(format: "%02X", $0) }.joined()
    }
}

@MainActor private extension LocalPipe {
    func sendSchedule(_ data: Data, key: RecordKey, step: ScheduleStep, request: Data? = nil) async throws {
        guard (1...(request == nil ? 32768 : 65536)).contains(data.count) else { throw TabLinkError.invalid }
        let frame = try key.seal(data, sequence: step.rawValue, header: Data(), requestHash: request.map(digest) ?? Data())
        try await send(bytes(UInt32(frame.count)) + frame)
    }

    func receiveSchedule(_ length: Data, key: RecordKey, step: ScheduleStep, request: Data? = nil) async throws -> Data {
        let limit = request == nil ? 32768 : 65536
        var reader = Reader(length)
        let count = try Int(reader.number(UInt32.self))
        guard (25...limit + 24).contains(count) else { throw TabLinkError.invalid }
        var frame = Reader(try await read(count))
        return try key.open(&frame, sequence: step.rawValue, header: Data(), requestHash: request.map(digest) ?? Data(),
                            limit: limit)
    }

    /// Listen for withdrawal while a person is still reviewing. No second
    /// request can precede the first reply. No third request is accepted.
    func monitor(allowed: @escaping @MainActor () -> Bool) -> Task<Data, Error> {
        Task {
            do {
                let header = try await read(4)
                guard allowed() else { throw TabLinkError.invalid }
                return header
            } catch { close(); throw error }
        }
    }
}

@MainActor package final class NearbyScheduleHost {
    package typealias Review = @MainActor (ScheduleStep, Data, String) async throws -> Data
    private let listener: NWListener
    private let grant: ScheduleInvitation
    private var pipe: LocalPipe?
    private var expiry: Task<Void, Never>?
    private var worker: Task<Void, Never>?
    private var acceptsConfirmation = false
    private var closed = false
    private var deadline: ContinuousClock.Instant
    package private(set) var code: String?
    package var onClose: (() -> Void)?
    var port: NWEndpoint.Port? { listener.port == .any ? nil : listener.port }

    package var connected: Bool {
        !closed && code == nil && pipe?.ready == true && deadline > .now && (try? grant.remaining(paired: true)) != nil
    }

    package convenience init(binding: Data, purpose: ReviewPurpose = .schedule, review: @escaping Review) throws {
        try self.init(binding: binding, purpose: purpose, loopback: false, review: review)
    }

    init(binding: Data, purpose: ReviewPurpose = .schedule, loopback: Bool, review: @escaping Review) throws {
        let invitation = try ScheduleInvitation(binding: binding, purpose: purpose)
        grant = invitation
        code = invitation.code
        let duration = try invitation.remaining(paired: false)
        deadline = .now + duration
        let parameters = try invitation.transport.parameters(loopback: loopback)
        if loopback { parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any) }
        listener = try NWListener(using: parameters)
        if !loopback {
            listener.service = NWListener.Service(name: invitation.transport.name, type: ScheduleInvitation.service,
                                                  domain: "local.")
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
                    defer { next?.cancel(); pipe.close() }
                    do {
                        guard try await pipe.read(1) == Data([1]) else { return }
                        let challenge = random32()
                        try await pipe.send(challenge)
                        let keys = invitation.keys(challenge)
                        var match = ""
                        for step in [ScheduleStep.preview, .confirm] {
                            let length: Data
                            if let next { length = try await next.value }
                            else { length = try await pipe.read(4) }
                            let data = try await pipe.receiveSchedule(length, key: keys.request, step: step)
                            if step == .preview {
                                try self?.open()
                                match = keys.match(data)
                            }
                            guard self?.connected == true else { return }
                            self?.acceptsConfirmation = false
                            next = pipe.monitor { [weak self] in self?.acceptsConfirmation == true }
                            let result = try await review(step, data, match)
                            guard self?.connected == true, !Task.isCancelled else { return }
                            self?.acceptsConfirmation = step == .preview
                            try await pipe.sendSchedule(result, key: keys.reply, step: step, request: data)
                        }
                        // Let the phone finish receiving the receipt before
                        // closing its socket. The phone closes on receipt.
                        pipe.deadline(.seconds(5))
                        _ = try await next?.value
                    } catch { /* A lost connection never starts another request. */ }
                }
            }
        }
        listener.start(queue: .main)
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            self?.close()
        }
    }

    isolated deinit { close() }

    private func open() throws {
        guard !closed, deadline > .now else { throw TabLinkError.expired }
        _ = try grant.remaining(paired: false)
        let time = min(try grant.remaining(paired: true), ContinuousClock.now.duration(to: deadline) + .seconds(180))
        expiry?.cancel()
        deadline = .now + time
        code = nil
        pipe?.deadline(time)
    }

    package func close() {
        guard !closed else { return }
        closed = true
        code = nil
        expiry?.cancel()
        worker?.cancel()
        listener.cancel()
        pipe?.close()
        onClose?()
        onClose = nil
    }
}

@MainActor package final class NearbyScheduleViewer {
    private let grant: ScheduleInvitation
    private let pipe: LocalPipe
    private var keys: ScheduleKeys?
    private var receiving: Task<Data, Error>?
    private var pending: ScheduleStep?
    private var completed = false
    private var deadline: ContinuousClock.Instant
    package var onClose: (() -> Void)? {
        get { pipe.onClose }
        set { pipe.onClose = newValue }
    }

    package var current: Bool {
        !pipe.closed && deadline > .now && (try? grant.remaining(paired: keys != nil)) != nil
    }

    package convenience init(binding: Data, code: String, purpose: ReviewPurpose = .schedule) throws {
        try self.init(binding: binding, code: code, purpose: purpose, loopback: nil)
    }

    init(binding: Data, code: String, purpose: ReviewPurpose = .schedule, loopback: NWEndpoint.Port?) throws {
        grant = try ScheduleInvitation(binding: binding, code: code, purpose: purpose)
        deadline = .now + (try grant.remaining(paired: false))
        let endpoint: NWEndpoint = if let loopback {
            .hostPort(host: "127.0.0.1", port: loopback)
        } else {
            .service(name: grant.transport.name, type: ScheduleInvitation.service, domain: "local.", interface: nil)
        }
        pipe = try LocalPipe(NWConnection(to: endpoint, using: grant.transport.parameters(loopback: loopback != nil)))
    }

    isolated deinit { close() }

    package func close() {
        receiving?.cancel()
        pipe.close()
    }

    package func preview(_ data: Data, matching: @MainActor (String) -> Void) async throws -> Data {
        try await exchange(.preview, data: data, matching: matching)
    }

    package func confirm(_ data: Data) async throws -> Data {
        try await exchange(.confirm, data: data, matching: { _ in })
    }

    private func exchange(_ step: ScheduleStep, data: Data, matching: @MainActor (String) -> Void) async throws -> Data {
        guard current, pending == nil, !completed, (step == .preview) == (keys == nil) else { throw TabLinkError.invalid }
        pending = step
        defer { pending = nil }
        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                if step == .preview {
                    while !pipe.ready && !pipe.closed { try await Task.sleep(for: .milliseconds(25)) }
                    try await pipe.send(Data([1]))
                    let challenge = try await pipe.read(32)
                    guard current else { throw TabLinkError.expired }
                    let time = min(try grant.remaining(paired: true), ContinuousClock.now.duration(to: deadline) + .seconds(180))
                    deadline = .now + time
                    pipe.deadline(time)
                    let keys = grant.keys(challenge)
                    self.keys = keys
                    matching(keys.match(data))
                }
                guard let keys, current else { throw TabLinkError.expired }
                try await pipe.sendSchedule(data, key: keys.request, step: step)
                let length: Data
                if let receiving { length = try await receiving.value }
                else { length = try await pipe.read(4) }
                let result = try await pipe.receiveSchedule(length, key: keys.reply, step: step, request: data)
                guard current else { throw TabLinkError.expired }
                if step == .preview {
                    receiving = pipe.monitor { [weak self] in self?.pending == .confirm }
                } else {
                    completed = true
                }
                return result
            } catch { close(); throw error }
        } onCancel: { [weak self] in Task { @MainActor in self?.close() } }
    }
}
#endif
