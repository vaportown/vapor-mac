// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(iOS)
import CryptoKit
import Foundation
import VaporCoreBindings

extension PairedInputSession {
    public static func open(code: String, host: String, deviceCredential: String,
                            current: @escaping @MainActor () -> Bool) throws -> PairedInputSession {
        let locator = try PairedInputLocator(code: code)
        guard current(), host.utf8.elementsEqual(locator.host_id.utf8) else { throw PairedInputError.unavailable }
        let data = try locator.json
        let tokens = KeychainTokenStore()
        let witness = SHA256.hash(data: Data(deviceCredential.utf8))
        let scope = SHA256.hash(data: Data(witness) + data).map { String(format: "%02x", $0) }.joined()
        let pending = KeychainTokenStore(service: "town.vapor.paired-input-receipts", account: scope)
        @MainActor func credential() throws -> String {
            guard current(), !Task.isCancelled, let token = try tokens.loadIfAvailable(),
                  SHA256.hash(data: Data(token.utf8)) == witness else { throw PairedInputError.unavailable }
            return token
        }
        let mount = "view-" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        let reader = try ScopedSessionsReaders.paired(locatorJSON: locator.view, deviceBearer: credential(), mount: mount)
        return PairedInputSession(locator: locator, reader: reader, current: { (try? credential()) != nil }) { valid in
            @MainActor func checked(_ op: @MainActor (String) async throws -> Data) async throws -> Data {
                guard valid() else { throw PairedInputError.unavailable }
                let result = try await op(credential())
                guard valid() else { throw PairedInputError.unavailable }
                return result
            }
            let channel = PairedInputEditor.Channel(current: valid, read: {
                try await checked { try await readPairedSessionInput(deviceCredential: $0, locatorJson: data) }
            }, send: { submission, begin in
                try await checked { token in
                    try begin()
                    return try await sendPairedSessionInput(deviceCredential: token, locatorJson: data, submissionJson: submission)
                }
            }, check: { id, cancel in
                try await checked {
                    if cancel { return try await cancelPairedSessionInput(deviceCredential: $0, locatorJson: data, requestId: id) }
                    return try await pairedSessionInputStatus(deviceCredential: $0, locatorJson: data, requestId: id)
                }
            }, load: {
                _ = try credential()
                guard let raw = try pending.loadIfAvailable() else { return [] }
                guard raw.utf8.count <= 512 else { throw PairedInputError.unavailable }
                return try JSONDecoder().decode([PairedInputEditor.Key].self, from: Data(raw.utf8))
            }, save: { keys in
                _ = try credential()
                guard !keys.isEmpty else { pending.delete(); return }
                try pending.save(token: String(decoding: JSONEncoder().encode(keys), as: UTF8.self))
            })
            return PairedInputEditor(locator: locator, channel: channel)
        }
    }
}
#endif

#if DEBUG && os(iOS) && targetEnvironment(simulator)
import os

/// The dedicated simulator exercises the same scoped reader, editor and
/// receipt checks without opening a camera, Keychain or network connection.
extension PairedInputSession {
    private final class PreviewReader: ScopedSessionsReading {
        let frame: OSAllocatedUnfairLock<String>
        let stream: AsyncStream<String>
        let continuation: AsyncStream<String>.Continuation
        init(frame: String) {
            self.frame = OSAllocatedUnfairLock(initialState: frame)
            (stream, continuation) = AsyncStream.makeStream(of: String.self)
            continuation.yield(frame)
        }
        func publish(_ snapshot: String) {
            frame.withLock { $0 = snapshot }
            continuation.yield(snapshot)
        }
        func currentMessage() -> String { frame.withLock { $0 } }
        func nextMessage() async -> String? {
            for await event in stream { return event }
            return nil
        }
        func page(offset: UInt16) -> Bool { false }
        func locate(id: String, revision: String) -> Bool { false }
        func stop() { continuation.finish() }
    }

    public static func syntheticCode() throws -> String {
        let data = Data(#"{"version":1,"issuer":"https://vapor.town","audience":"vapor.sessions.input.v1","host_id":"studio","device_id":"phone","grant_id":"i-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","view_id":"g-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","row_id":"r-cccccccccccccccccccccccccccccccc"}"#.utf8)
        return try PairedInputLocator.code(for: data)
    }

    public static func synthetic() throws -> PairedInputSession {
        let locator = try PairedInputLocator(code: syntheticCode())
        let data = try locator.json
        func snapshot(_ status: String, revision: String) -> String {
            #"{"kind":"snapshot","total":1,"offset":0,"rows":[{"mode":"live","id":"\#(locator.row_id)","revision":"v-\#(revision)","name":"Build iOS companion","status":"\#(status)","project":"Vapor"}]}"#
        }
        let reader = PreviewReader(frame: snapshot("working", revision: String(repeating: "d", count: 32)))
        let expires = UInt64(Date().timeIntervalSince1970) + 300
        let target = String(decoding: data, as: UTF8.self)
        let turn = String(repeating: "e", count: 32)
        let working = Data(#"{"locator":\#(target),"idle":false,"prompt_revision":1,"actions":["reply","queue","steer"],"steer_turn":"\#(turn)","expires_at":\#(expires)}"#.utf8)
        let idle = Data(#"{"locator":\#(target),"idle":true,"prompt_revision":2,"actions":["reply","queue","steer"],"expires_at":\#(expires)}"#.utf8)
        var queued: String?
        var steering: String?
        var finished = false
        return PairedInputSession(locator: locator, reader: reader, current: { true }) { current in
            let channel = PairedInputEditor.Channel(current: current, read: { finished ? idle : working }, send: { payload, begin in
                try begin()
                guard !finished, let item = try JSONSerialization.jsonObject(with: payload) as? [String: Any],
                      item["prompt_revision"] as? Int == 1, let id = item["request_id"] as? String
                else { throw PairedInputError.unavailable }
                if let queued, id != queued, steering == nil, item["timing"] as? String == "steer",
                   item["steer_turn"] as? String == turn, item["text"] as? String == "Use the local mirror" {
                    steering = id
                    return Data(#"{"request_id":"\#(id)","phase":"submitted"}"#.utf8)
                }
                guard queued == nil, id != steering else { throw PairedInputError.unavailable }
                if item["timing"] as? String == "steer", item["steer_turn"] as? String == turn,
                   item["text"] as? String == "Check the tests" {
                    finished = true
                    reader.publish(snapshot("idle", revision: String(repeating: "f", count: 32)))
                    return Data(#"{"request_id":"\#(id)","phase":"refused"}"#.utf8)
                }
                guard item["timing"] as? String == "queue", item["text"] as? String == "Check the app"
                else { throw PairedInputError.unavailable }
                queued = id
                return Data(#"{"request_id":"\#(id)","phase":"queued"}"#.utf8)
            }, check: { id, cancel in
                guard queued == id else { throw PairedInputError.unavailable }
                if cancel { queued = nil }
                let phase = cancel ? "cancelled" : "queued"
                return Data(#"{"request_id":"\#(id)","phase":"\#(phase)"}"#.utf8)
            }, load: { [] }, save: { _ in })
            return PairedInputEditor(locator: locator, channel: channel)
        }
    }
}
#endif
