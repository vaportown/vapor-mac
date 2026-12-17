// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG && targetEnvironment(simulator)
import CryptoKit
import Foundation
import UIKit
import VaporTabLink

/// A synthetic Mac and phone in one simulator process. No relay, Keychain, camera, or OS prompts.
@available(iOS 26, *)
@MainActor final class TabFixture {
    /// The two simulated peers share the time spent waiting between exchanges.
    /// Suspending the simulator for a screenshot does not advance either clock.
    @MainActor final class PreviewClock {
        private let origin = Date()
        private(set) var elapsed = Duration.zero

        var timestamp: Date {
            let parts = elapsed.components
            return origin.addingTimeInterval(Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
        }

        func sleep(_ duration: Duration) async throws {
            try await Task.sleep(for: duration)
            try Task.checkCancellation()
            elapsed += duration
        }
    }

    private let previewClock: PreviewClock?
    private var timestamp: Date { previewClock?.timestamp ?? Date() }

    private let host: TabHost
    private let context: TabContext
    private let phone = P256.Signing.PrivateKey()
    private let offer = UUID()
    private var revision: UInt64 = 0
    private var firstFrame: TabFrame?
    private(set) var selectedSlot: Int?
    private(set) var pin: IOSTabPin?
    private(set) var commands: [TabCommand] = []
    private(set) var proofs: [Bool] = []
    var connected = true
    var authenticated = true
    var changeNextPoll = false
    var loseNextResponse = false
    var beforeSign: (() async -> Void)?
    var afterRequest: ((TabCommand) async -> Void)?

    var duringDiscovery: (() -> Void)?
    var localAvailable = true
    var localClosed = false
    var patchNextUpdate = false
    private(set) var localRequests: [TabCommand] = []

    @MainActor private final class Local: IOSTabLocalPath {
        let fixture: TabFixture
        init(_ fixture: TabFixture) { self.fixture = fixture }
        var connected: Bool { fixture.localAvailable && !fixture.localClosed }
        func waitForConnection() async throws -> Bool {
            fixture.duringDiscovery?()
            return connected
        }
        func update(_ request: Data) async throws -> Data { try await fixture.receive(request, local: true) }
        func close() { fixture.localClosed = true }
    }

    init(streaming: Bool = false, previewClock: PreviewClock? = nil) throws {
        self.previewClock = previewClock
        let mac = P256.Signing.PrivateKey()
        host = try TabHost(hostPublicKey: mac.publicKey.x963Representation, peer: nil, streaming: streaming) {
            try mac.signature(for: $0).derRepresentation
        }
        context = try TabContext(ownerID: "fixture", hostID: "mac", hostDeviceID: "desktop", deviceID: "phone")
    }

    func actions() -> IOSTabActions {
        var actions = tabActions()
        if let previewClock {
            actions.now = { previewClock.elapsed }
            actions.previewTimestamp = { previewClock.timestamp }
            actions.sleep = { try await previewClock.sleep($0) }
        }
        return actions
    }

    private func tabActions() -> IOSTabActions {
        IOSTabActions(hostID: context.hostID, allowed: { self.connected }, load: { self.pin },
                      save: { self.pin = $0 }, forget: { self.pin = nil },
                      generate: { IOSTabKey(representation: Data(), publicKey: self.phone.publicKey.x963Representation) },
                      sign: { _, bytes, pairing in
                          self.proofs.append(pairing)
                          await self.beforeSign?()
                          guard self.authenticated else { throw IOSTabError.presence }
                          return try self.phone.signature(for: bytes).derRepresentation
                      }, exchange: { try await self.receive($0) }, localPath: { _ in
                          self.localClosed = false
                          return Local(self)
                      })
    }

    func invitation() throws -> String { try host.beginPairing(now: timestamp) }

    /// The Mac stopped sharing, then offered the same handoff with its saved pairing.
    func stopAndShareAgain() { host.stop() }

    private func receive(_ bytes: Data, local: Bool = false) async throws -> Data {
        let event = try host.receive(bytes, context: context, offered: pin == nil ? nil : offer, now: timestamp, local: local)
        switch event {
        case .paired(_, let reply), .reply(let reply): return reply
        case .command(_, let command):
            commands.append(command)
            if local { localRequests.append(command) }
            await afterRequest?(command)
            let response: TabReply
            switch command {
            case .stop, .returnToAgent:
                response = .ended
                revision = 0
                selectedSlot = nil
            case .startLocal, .heartbeat:
                response = .acknowledged
            case .localUpdate where patchNextUpdate && revision > 0:
                patchNextUpdate = false
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                let size = CGSize(width: 32, height: 16)
                let data = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.88) { canvas in
                    UIColor.blue.setFill()
                    canvas.fill(CGRect(origin: .zero, size: size))
                }
                let rect = try TabRegion(x: 12, y: 20, width: 32, height: 16, base: revision)
                revision += 1
                response = .frame(try TabFrame(jpeg: data, width: 960, height: 720, origin: "https://calendar.example",
                                               revision: revision, region: rect))
            case .poll where revision > 0 && !changeNextPoll,
                 .updates where revision > 0 && !changeNextPoll,
                 .localUpdate where revision > 0 && !changeNextPoll:
                response = .unchanged
            default:
                changeNextPoll = false
                if case let .tap(x, y, _) = command {
                    let point = CGPoint(x: x * 960, y: y * 720)
                    if let slot = (0..<3).first(where: { Self.slotRect($0).contains(point) }) { selectedSlot = slot }
                }
                if host.stream != nil, command != .localUpdate {
                    changeNextPoll = true
                    response = .acknowledged
                } else {
                    revision += 1
                    if revision == 1, selectedSlot == nil, let firstFrame {
                        self.firstFrame = nil
                        response = .frame(firstFrame)
                    } else {
                        response = .frame(try page(revision))
                    }
                }
            }
            let reply = try host.respond(response, now: timestamp)
            if loseNextResponse {
                loseNextResponse = false
                throw URLError(.networkConnectionLost)
            }
            return reply
        }
    }

    static func slotRect(_ index: Int) -> CGRect {
        CGRect(x: 72, y: CGFloat(310 + 110 * index), width: 816, height: 88)
    }

    func prepareFirstFrame() async throws {
        let frame = try page(1)
        // Load the simulator's JPEG decoder on the same path as the session.
        // The session still receives the encoded bytes and decodes them itself.
        _ = try await Task.detached(priority: .userInitiated) { try TabImage(frame) }.value
        firstFrame = frame
    }

    func page(_ revision: UInt64) throws -> TabFrame {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 960, height: 720), format: format)
        let jpeg = renderer.jpegData(withCompressionQuality: 0.92) { renderer in
            let draw: (String, CGFloat, CGFloat, CGFloat, UIColor) -> Void = { text, x, y, size, color in
                text.draw(at: CGPoint(x: x, y: y), withAttributes: [
                    .font: UIFont.systemFont(ofSize: size, weight: .medium), .foregroundColor: color
                ])
            }
            let blue = UIColor(red: 0.04, green: 0.27, blue: 0.61, alpha: 1)
            UIColor.white.setFill()
            renderer.fill(CGRect(x: 0, y: 0, width: 960, height: 720))
            draw("Team calendar", 72, 64, 32, blue)
            draw("Pick a meeting time", 72, 140, 52, .black)
            draw("Tuesday, December 15", 72, 220, 30, .darkGray)
            for (i, slot) in ["9 am", "10 am", "11 am"].enumerated() {
                let rect = Self.slotRect(i)
                let selected = self.selectedSlot == i
                (selected ? blue : blue.withAlphaComponent(0.09)).setFill()
                UIBezierPath(roundedRect: rect, cornerRadius: 12).fill()
                draw(selected ? slot + " selected" : slot, 104, rect.minY + 22, 32, selected ? .white : blue)
            }
        }
        return try TabFrame(jpeg: jpeg, width: 960, height: 720, origin: "https://calendar.example", revision: revision)
    }
}
#endif
