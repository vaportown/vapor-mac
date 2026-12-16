// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if compiler(>=6.2) && canImport(CryptoKit)
import Foundation

extension TabCommand {
    /// Uniform length keeps taps, scrolls, and polls indistinguishable in transit.
    fileprivate var body: Data {
        let fields: (UInt8, UInt64, UInt64, UInt64) = switch self {
        case .poll: (1, 0, 0, 0)
        case .updates: (6, 0, 0, 0)
        case .startLocal: (7, 0, 0, 0)
        case .localUpdate: (8, 0, 0, 0)
        case .heartbeat: (9, 0, 0, 0)
        case let .tap(x, y, revision): (2, revision, x.bitPattern, y.bitPattern)
        case let .scroll(fraction, revision): (3, revision, fraction.bitPattern, 0)
        case .stop: (4, 0, 0, 0)
        case let .returnToAgent(revision): (5, revision, 0, 0)
        }
        return Data([fields.0]) + bytes(fields.1) + bytes(fields.2) + bytes(fields.3)
    }

    fileprivate init(body: Data) throws {
        var reader = Reader(body)
        let tag = try reader.number(UInt8.self)
        let rev = try reader.number(UInt64.self)
        let a = try reader.number(UInt64.self)
        let b = try reader.number(UInt64.self)
        try reader.finish()
        switch tag {
        case 1 where rev == 0 && a == 0 && b == 0: self = .poll
        case 6 where rev == 0 && a == 0 && b == 0: self = .updates
        case 7 where rev == 0 && a == 0 && b == 0: self = .startLocal
        case 8 where rev == 0 && a == 0 && b == 0: self = .localUpdate
        case 9 where rev == 0 && a == 0 && b == 0: self = .heartbeat
        case 2: self = .tap(x: Double(bitPattern: a), y: Double(bitPattern: b), revision: rev)
        case 3 where b == 0: self = .scroll(fraction: Double(bitPattern: a), revision: rev)
        case 4 where rev == 0 && a == 0 && b == 0: self = .stop
        case 5 where a == 0 && b == 0: self = .returnToAgent(revision: rev)
        default: throw TabLinkError.invalid
        }
    }

    fileprivate var endsView: Bool {
        switch self {
        case .stop, .returnToAgent: true
        default: false
        }
    }
}

extension TabReply {
    var body: Data {
        switch self {
        case .ended: return Data([0])
        case .unchanged: return Data([1])
        case .acknowledged: return Data([4])
        case let .frame(frame):
            let origin = Data(frame.origin.utf8)
            var body = Data([frame.region == nil ? 2 : 3])
            body.append(bytes(frame.revision))
            body.append(bytes(UInt16(frame.width)))
            body.append(bytes(UInt16(frame.height)))
            body.append(bytes(UInt16(origin.count)))
            body.append(origin)
            if let rect = frame.region {
                body.append(bytes(rect.base))
                for value in [rect.x, rect.y, rect.width, rect.height] {
                    body.append(bytes(UInt16(value)))
                }
            }
            body.append(frame.jpeg)
            return body
        }
    }

    init(body: Data) throws {
        var reader = Reader(body)
        let type = try reader.number(UInt8.self)
        switch type {
        case 0: self = .ended
        case 1: self = .unchanged
        case 4: self = .acknowledged
        case 2, 3:
            let revision = try reader.number(UInt64.self)
            let width = try reader.number(UInt16.self)
            let height = try reader.number(UInt16.self)
            let length = try reader.number(UInt16.self)
            guard length <= 512, let origin = try String(data: reader.take(Int(length)), encoding: .utf8)
            else { throw TabLinkError.invalid }
            var region: TabRegion?
            if type == 3 {
                let base = try reader.number(UInt64.self)
                region = try TabRegion(x: Int(reader.number(UInt16.self)), y: Int(reader.number(UInt16.self)),
                                       width: Int(reader.number(UInt16.self)), height: Int(reader.number(UInt16.self)), base: base)
            }
            self = .frame(try TabFrame(jpeg: reader.rest(limit: TabFrame.maxBytes),
                                       width: Int(width), height: Int(height), origin: origin, revision: revision, region: region))
        default: throw TabLinkError.invalid
        }
        try reader.finish()
    }
}

/// There is room for exactly one input until the matching reply is authenticated.
/// A slow connection pauses future polls. It cannot evict an earlier command.
// spec[impl view.remote.stills-sealed]
@available(macOS 26, iOS 26, *)
struct Exchange {
    let target: UUID
    let stream: TabStream?
    private let input: RecordKey
    private let output: RecordKey
    private let opened: Date
    private var lastRequest: Date
    private var lastAction: Date
    private var tokens = 5.0
    private var localTokens = 2.0
    private var lastLocal: Date?
    private var needsRefresh = false
    var localStream: TabStream? { lastLocal == nil ? nil : stream }
    private var sequence: UInt64 = 0
    private var pending: (command: TabCommand, hash: Data)?
    private var lastFrame: (revision: UInt64, origin: String, width: Int, height: Int)?

    init(challenge: Challenge, now: Date) {
        stream = challenge.stream
        target = challenge.target
        input = challenge.input
        output = challenge.output
        opened = now
        lastRequest = now
        lastAction = now
    }

    func check(_ now: Date) throws {
        try checkTime(now, since: opened, lifetime: 600)
        try checkTime(now, since: lastAction, lifetime: 120)
        try checkTime(now, since: lastRequest, lifetime: 8)
    }

    private mutating func start(_ command: TabCommand, now: Date) throws {
        try check(now)
        guard pending == nil, sequence < UInt64.max else { throw TabLinkError.unavailable }
        // Only requests arriving through the paired relay refresh the
        // heartbeat. Local updates have their own limit and never refill it.
        if command == .localUpdate {
            guard let lastLocal, now >= lastLocal else { throw TabLinkError.invalid }
            localTokens = min(2, localTokens + now.timeIntervalSince(lastLocal) * 20)
            guard localTokens >= 1 else { throw TabLinkError.unavailable }
            localTokens -= 1
            self.lastLocal = now
        } else {
            tokens = min(5, tokens + now.timeIntervalSince(lastRequest) * 5)
            guard tokens >= 1 else { throw TabLinkError.unavailable }
            tokens -= 1
            lastRequest = now
        }
        switch command {
        case let .tap(x, y, revision):
            guard !needsRefresh, lastFrame?.revision == revision, (0..<1).contains(x), (0..<1).contains(y)
            else { throw TabLinkError.invalid }
            lastAction = now
        case let .scroll(fraction, revision):
            guard !needsRefresh, lastFrame?.revision == revision, (-1...1).contains(fraction), fraction != 0
            else { throw TabLinkError.invalid }
            lastAction = now
        case let .returnToAgent(revision):
            guard !needsRefresh, lastFrame?.revision == revision else { throw TabLinkError.invalid }
        case .poll, .updates:
            guard command == .poll || stream != nil else { throw TabLinkError.invalid }
            lastLocal = nil
        case .startLocal:
            guard stream != nil, sequence == 0 else { throw TabLinkError.invalid }
            lastLocal = now
        case .heartbeat:
            guard localStream != nil else { throw TabLinkError.invalid }
        case .localUpdate, .stop: break
        }
        sequence += 1
    }

    mutating func request(_ command: TabCommand, now: Date) throws -> Data {
        try start(command, now: now)
        let data = try input.seal(command.body, sequence: sequence, header: Packet.request.header)
        pending = (command, digest(data))
        return data
    }

    mutating func command(_ reader: inout Reader, request: Data, now: Date) throws -> TabCommand {
        guard sequence < UInt64.max else { throw TabLinkError.expired }
        let body = try input.open(&reader, sequence: sequence + 1, header: Packet.request.header, limit: 25)
        let command = try TabCommand(body: body)
        try start(command, now: now)
        pending = (command, digest(request))
        return command
    }

    private mutating func finish(_ reply: TabReply) throws {
        guard let pending, !pending.command.endsView || reply == .ended else { throw TabLinkError.invalid }
        let controlOnly = localStream != nil && pending.command != .localUpdate
        guard reply == .ended || (reply == .acknowledged) == controlOnly else { throw TabLinkError.invalid }
        switch reply {
        case .ended: break
        case .acknowledged:
            switch pending.command {
            case .tap, .scroll: needsRefresh = true
            default: break
            }
        case .unchanged:
            needsRefresh = false
            guard lastFrame != nil else { throw TabLinkError.invalid }
        case let .frame(frame):
            if let rect = frame.region {
                guard pending.command == .updates || pending.command == .localUpdate,
                      lastFrame?.revision == rect.base else { throw TabLinkError.invalid }
            }
            if let previous = lastFrame {
                guard frame.revision > previous.revision, frame.origin == previous.origin,
                      frame.width == previous.width, frame.height == previous.height
                else { throw TabLinkError.invalid }
            }
            lastFrame = (frame.revision, frame.origin, frame.width, frame.height)
            needsRefresh = false
        }
        self.pending = nil
    }

    mutating func respond(_ reply: TabReply, now: Date) throws -> Data {
        try check(now)
        guard let pending else { throw TabLinkError.unavailable }
        try finish(reply)
        return try output.seal(reply.body, sequence: sequence, header: Packet.reply.header, requestHash: pending.hash)
    }

    mutating func receive(_ data: Data, now: Date) throws -> TabReply {
        try check(now)
        var reader = Reader(data)
        guard let pending, try reader.header(limit: 524_288) == .reply else { throw TabLinkError.invalid }
        let body = try output.open(&reader, sequence: sequence, header: Packet.reply.header,
                                   requestHash: pending.hash, limit: TabFrame.maxBytes + 543)
        let reply = try TabReply(body: body)
        try finish(reply)
        return reply
    }
}
#endif
