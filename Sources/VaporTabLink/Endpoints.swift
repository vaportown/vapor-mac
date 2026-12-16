// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if compiler(>=6.2) && canImport(CryptoKit)
import CryptoKit
import Foundation

/// One host holds one pairing and at most one offered handoff. The browser
/// supplies the offer on every request and withdraws it locally with stop().
@available(macOS 26, iOS 26, *)
@MainActor public final class TabHost {
    private enum State {
        case idle
        case pairing(Invitation)
        case opening(Challenge)
        case active(Exchange)
        case signing
    }

    private var state: State = .idle
    private let hostPublicKey: Data
    private let streaming: Bool
    private let sign: @MainActor (Data) throws -> Data
    public private(set) var peer: TabPeer?

    public init(hostPublicKey: Data, peer: TabPeer?, streaming: Bool = false,
                sign: @escaping @MainActor (Data) throws -> Data) throws {
        _ = try Pins.key(hostPublicKey)
        if let peer, peer.hostPublicKey != hostPublicKey { throw TabLinkError.unauthorized }
        self.streaming = streaming
        self.hostPublicKey = hostPublicKey
        self.peer = peer
        self.sign = sign
    }

    public var activeHandoff: UUID? {
        if case let .active(exchange) = state { return exchange.target }
        return nil
    }

    public var stream: TabStream? {
        guard case let .active(exchange) = state else { return nil }
        return exchange.localStream
    }

    public func beginPairing(now: Date) throws -> String {
        guard peer == nil, case .idle = state else { throw TabLinkError.unavailable }
        let invitation = try Invitation(host: hostPublicKey, now: now)
        state = .pairing(invitation)
        return invitation.qr
    }

    /// Each attempt consumes its pending challenge before signature verification.
    /// A signer that runs the main event loop must never undo a local stop.
    public func receive(_ request: Data, context: TabContext, offered: UUID?, now: Date,
                        local: Bool = false) throws -> TabHostEvent {
        let previous = state
        state = .signing
        defer { if case .signing = state { stop() } }
        var reader = Reader(request)
        let packet = try reader.header(limit: 8192)
        if local {
            guard case .active = previous, packet == .request else { throw TabLinkError.invalid }
        }
        if case let .pairing(invitation) = previous {
            guard packet == .pair, offered == nil, peer == nil else { throw TabLinkError.unavailable }
            try invitation.check(now)
            let (peer, pins) = try invitation.verify(&reader, context: context)
            let confirm = transcript("pair-host", pins.identity, digest(request))
            let signature = try sign(confirm)
            try Pins.verify(signature, for: confirm, by: pins.host)
            guard case .signing = state else { throw TabLinkError.unavailable }
            self.peer = peer
            state = .idle
            return .paired(peer, Packet.paired.header + signature)
        }
        guard let offered, let peer, context == peer.context else { throw TabLinkError.unauthorized }
        switch (previous, packet) {
        case (.idle, .challenge):
            let pins = try Pins(hostID: context.hostID, host: hostPublicKey, viewer: peer.viewerPublicKey)
            let (challenge, answer) = try Challenge.answer(&reader, target: offered, pins: pins, now: now,
                                                            streaming: streaming, sign: sign)
            guard case .signing = state else { throw TabLinkError.unavailable }
            state = .opening(challenge)
            return .reply(answer)
        case let (.opening(challenge), .open) where challenge.target == offered:
            let answer = try challenge.open(&reader, now: now, sign: sign)
            guard case .signing = state else { throw TabLinkError.unavailable }
            state = .active(Exchange(challenge: challenge, now: now))
            return .reply(answer)
        case (.active(var exchange), .request) where exchange.target == offered:
            let command = try exchange.command(&reader, request: request, now: now)
            // The local connection never admits a control command. The
            // paired relay remains the only path for presence and input.
            guard local == (command == .localUpdate) else { throw TabLinkError.invalid }
            state = .active(exchange)
            return .command(offered, command)
        default: throw TabLinkError.unavailable
        }
    }

    public func respond(_ reply: TabReply, now: Date) throws -> Data {
        guard case .active(var exchange) = state else { throw TabLinkError.unavailable }
        state = .idle
        let answer = try exchange.respond(reply, now: now)
        if reply != .ended { state = .active(exchange) }
        return answer
    }

    @discardableResult public func expire(now: Date) -> Bool {
        do {
            switch state {
            case let .pairing(invitation): try invitation.check(now)
            case let .opening(challenge): try challenge.check(now, clock: .host)
            case let .active(exchange): try exchange.check(now)
            case .idle, .signing: break
            }
            return false
        } catch {
            stop()
            return true
        }
    }

    public func stop() { state = .idle }

    public func forget() {
        stop()
        peer = nil
    }
}

/// Every operation consumes its expected predecessor before touching incoming
/// bytes. A failed exchange needs a fresh viewer and a new presence check.
@available(macOS 26, iOS 26, *)
@MainActor public final class TabViewer {
    private enum State {
        case ready
        case offered(Offer)
        case signing(Challenge)
        case opening(Challenge, Data)
        case active(Exchange)
        case stopped
    }

    private let pins: Pins
    private var state: State = .ready

    public init(hostID: String, hostPublicKey: Data, viewerPublicKey: Data) throws {
        pins = try Pins(hostID: hostID, host: hostPublicKey, viewer: viewerPublicKey)
    }

    public var stream: TabStream? {
        guard case let .active(exchange) = state else { return nil }
        return exchange.stream
    }

    public func challenge() throws -> Data {
        guard case .ready = consume() else { throw TabLinkError.unavailable }
        let offer = try Offer(pins: pins)
        state = .offered(offer)
        return offer.request
    }

    /// A session shortcut can narrow the offer, never choose or authorize a tab.
    /// Refuse a changed request before asking the person for device presence.
    // spec[impl view.remote.biometric-presence+2]
    public func prepare(_ reply: Data, now: Date, expectedRequest: String? = nil) throws -> Data {
        guard case let .offered(offer) = consume() else { throw TabLinkError.unavailable }
        let challenge = try offer.verify(reply, pins: pins, now: now)
        if let expectedRequest {
            let bytes = Data(("vapor.browser.request.v1:" + challenge.target.uuidString).utf8)
            let offered = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            guard offered.utf8.elementsEqual(expectedRequest.utf8) else { throw TabLinkError.unavailable }
        }
        state = .signing(challenge)
        return challenge.presence
    }

    public func open(signature: Data, now: Date) throws -> Data {
        guard case let .signing(challenge) = consume() else { throw TabLinkError.unavailable }
        try challenge.verifyPresence(signature, now: now, clock: .viewer)
        state = .opening(challenge, signature)
        return Packet.open.header + signature
    }

    public func accept(_ reply: Data, now: Date) throws {
        guard case let .opening(challenge, signature) = consume() else { throw TabLinkError.unavailable }
        try challenge.verifyOpen(reply, proof: signature, now: now)
        state = .active(Exchange(challenge: challenge, now: now))
    }

    public func request(_ command: TabCommand, now: Date) throws -> Data {
        guard case .active(var exchange) = consume() else { throw TabLinkError.unavailable }
        let request = try exchange.request(command, now: now)
        state = .active(exchange)
        return request
    }

    public func receive(_ reply: Data, now: Date) throws -> TabReply {
        guard case .active(var exchange) = consume() else { throw TabLinkError.unavailable }
        let reply = try exchange.receive(reply, now: now)
        if reply != .ended { state = .active(exchange) }
        return reply
    }

    public func stop() { state = .stopped }

    private func consume() -> State {
        defer { stop() }
        return state
    }
}
#endif
