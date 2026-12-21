// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(iOS)
import CryptoKit
import Foundation
import VaporCoreBindings

extension PairedReceipt {
    // The question may be closed or the person may be reading another
    // session. Hold only the next delay and re-read the store on wake.
    private static var expiry: Task<Void, Never>?
    private static func schedule(_ delay: UInt64?) {
        expiry?.cancel()
        expiry = nil
        guard let delay else { return }
        expiry = Task {
            do { try await Task.sleep(for: .seconds(Int64(delay))) } catch { return }
            guard !Task.isCancelled else { return }
            expiry = nil
            removeExpired()
        }
    }

    private static var local: Store {
        let records = KeychainTokenStore(service: "town.vapor.pending-answers", account: "receipts.v1")
        return Store(read: { try records.loadIfAvailable() }, write: { value in
            if let value { try records.save(token: value) }
            else { records.delete() }
        }, now: { UInt64(max(0, Date().timeIntervalSince1970)) }, schedule: schedule)
    }

    public static func signedOut() { try? local.clear() }
    public static func removeExpired() { try? local.prune() }

    fileprivate static func index(_ task: TaskRecord, witness: Data, key: (Data) -> String) throws -> Index {
        guard let host = task.hostId else { throw PairedQuestionError.unavailable }
        let scope = try PairedQuestionSession(task).key(witness: witness, using: key)
        return Index(store: local, host: host, scope: scope)
    }

    public static func open(task: TaskRecord, deviceCredential: String,
                            current: @escaping @MainActor () -> Bool) throws -> PairedReceipt? {
        guard current(), try local.read() != nil else { return nil }
        let witness = Data(SHA256.hash(data: Data(deviceCredential.utf8)))
        let key = NotificationFormAccess.deviceReceiptKey(defaults: .standard)
        let index = try index(task, witness: witness, key: key)
        let tokens = KeychainTokenStore()
        let session = Data(task.id.utf8)
        return try index.open(current: current) { locator, id in
            // The original send also saved the per-grant retry ID. A different
            // locator must never be enough to direct the read to another answer.
            let grant = key(witness + locator + session)
            let ids = KeychainTokenStore(service: "town.vapor.paired-question-receipt", account: grant)
            @MainActor func credential() throws -> String {
                guard !Task.isCancelled, current(), let token = try tokens.loadIfAvailable(),
                      Data(SHA256.hash(data: Data(token.utf8))) == witness, try ids.loadIfAvailable() == id
                else { throw PairedQuestionError.unavailable }
                return token
            }
            let result = try await pairedNotificationReceipt(deviceCredential: credential(), locatorJson: locator, requestId: id)
            _ = try credential()
            return result
        }
    }
}

extension PairedSessionQuestion {
    /// Hold a witness of the signed-in device, never a second copy of the bearer.
    /// The service verifies recipient, pairing and grant at each SDK request.
    public static func open(code: String, task: TaskRecord, deviceCredential: String,
                            current: @escaping @MainActor () -> Bool) throws -> PairedSessionQuestion {
        guard let host = task.hostId else { throw PairedQuestionError.unavailable }
        let session = task.id
        let locator = try PairedQuestionLocator(code: code, host: host)
        let data = try locator.json
        let tokens = KeychainTokenStore()
        let witness = SHA256.hash(data: Data(deviceCredential.utf8))
        let key = NotificationFormAccess.deviceReceiptKey(defaults: .standard)
        let scope = key(Data(witness) + data + Data(session.utf8))
        let ids = KeychainTokenStore(service: "town.vapor.paired-question-receipt", account: scope)
        @MainActor func credential() throws -> String {
            guard !Task.isCancelled, current(), let token = try tokens.loadIfAvailable(),
                  SHA256.hash(data: Data(token.utf8)) == witness else { throw PairedQuestionError.unavailable }
            return token
        }
        _ = try credential()
        @MainActor func checked(_ action: @MainActor (String) async throws -> Data) async throws -> Data {
            let result = try await action(credential())
            _ = try credential()
            return result
        }
        let channel = Channel(
            subject: NotificationAnswerSubject(host: host, mountID: scope, surface: "ios", receiptKey: key),
            show: {
                try await checked { try await showPairedNotification(deviceCredential: $0, locatorJson: data) }
            },
            answer: { input in
                try await checked { try await answerPairedNotification(deviceCredential: $0, locatorJson: data, submissionJson: input) }
            },
            receipt: { id in
                try await checked { try await pairedNotificationReceipt(deviceCredential: $0, locatorJson: data, requestId: id) }
            },
            remembered: {
                _ = try credential()
                return try ids.loadIfAvailable()
            },
            remember: { id in
                _ = try credential()
                guard PairedQuestionLocator.receiptID(id) else { throw PairedQuestionError.unavailable }
                if let saved = try ids.loadIfAvailable() {
                    guard id == saved else { throw PairedQuestionError.unavailable }
                } else {
                    try ids.save(token: id)
                }
            },
            pending: try PairedReceipt.index(task, witness: Data(witness), key: key)
        )
        return PairedSessionQuestion(locator: locator, session: session, channel: channel, current: current)
    }
}
#endif

#if DEBUG && targetEnvironment(simulator) && os(iOS)
/// A unique simulator-only file holds the opaque receipt across the two
/// launches. The synthetic Mac records how many answers it got.
@MainActor
private struct AnswerFixture {
    let index: PairedReceipt.Index
    let sent: URL

    init?(_ task: TaskRecord, id: UUID?) throws {
        guard let id, task.hostId == "studio", task.id == "studio-build" else { return nil }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(id.uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        sent = root.appendingPathComponent("sent")
        let file = root.appendingPathComponent("pending")
        let store = PairedReceipt.Store(read: {
            guard FileManager.default.fileExists(atPath: file.path) else { return nil }
            return try String(contentsOf: file, encoding: .utf8)
        }, write: { text in
            if let text { try Data(text.utf8).write(to: file, options: .atomic) }
            else { try FileManager.default.removeItem(at: file) }
        }, now: { 100 })
        let scope = try PairedQuestionSession(task).key(witness: Data(id.uuidString.utf8)) {
            SHA256.hash(data: $0).prefix(16).map { String(format: "%02x", $0) }.joined()
        }
        index = PairedReceipt.Index(store: store, host: "studio", scope: scope)
    }
}

extension PairedReceipt {
    public static func synthetic(task: TaskRecord, id: UUID?, current: @escaping @MainActor () -> Bool) throws -> PairedReceipt? {
        guard let fixture = try AnswerFixture(task, id: id) else { return nil }
        return try fixture.index.open(current: current) { data, id in
            guard try PairedQuestionLocator(data).notification_id == "ntf_review",
                  try Data(contentsOf: fixture.sent) == Data(id.utf8) else { throw URLError(.badServerResponse) }
            return Data(#"{"request_id":"\#(id)","disposition":"applied"}"#.utf8)
        }
    }
}

extension PairedSessionQuestion {
    public func advanceToSyntheticDeadline() {
        if let deadline = form?.answerDeadline { clockDidChange(at: deadline) }
    }

    /// Dedicated simulator journey. No camera, network, or Keychain access.
    public static func synthetic(task: TaskRecord, id fixtureID: UUID?, permission: Bool = false, timed: Bool = false,
                                 withdrawn: @escaping @MainActor () -> Bool = { false }) throws -> PairedSessionQuestion {
        guard let host = task.hostId else { throw PairedQuestionError.unavailable }
        let fixture = try AnswerFixture(task, id: fixtureID)
        let bytes = Data(#"{"version":1,"issuer":"https://vapor.town","audience":"vapor.notifications.answer.paired.v1","host_id":"studio","device_id":"phone","grant_id":"n-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","notification_id":"ntf_review","seen_updated":"2026-12-17T10:00:00.000Z"}"#.utf8)
        let locator = try PairedQuestionLocator(code: PairedQuestionLocator.code(for: bytes), host: host)
        let id = String(repeating: "9", count: 32)
        var saved: String?
        var received = false
        let channel = Channel(
            subject: NotificationAnswerSubject(host: host, mountID: "example", surface: "ios", receiptKey: { _ in id }),
            show: {
                guard !withdrawn() else { throw URLError(.resourceUnavailable) }
                if permission {
                    let timer = timed ? #""expires":"2099-12-17T10:00:00.125Z","# : ""
                    return Data(#"""
                    {"id":"ntf_review","session_id":"studio-build","state":"open","updated":"2026-12-17T10:00:00.000Z",
                     "title":"Edit **plan.md**?","body":"Update the [release](plan) section.","detail":"Write `plan.md`",
                     "request":{\#(timer)"answer_path":"mailbox","answer":{"kind":"approval"},"actions":[
                       {"id":"allow_once","label":"Allow once","surfaces":["ios"]},
                       {"id":"reject_once","label":"Reject once","surfaces":["ios"]}]}}
                    """#.utf8)
                }
                return Data(#"{"id":"ntf_review","session_id":"studio-build","title":"When should I run the tests?","state":"open","updated":"2026-12-17T10:00:00.000Z","request":{"answer_path":"mailbox","answer":{"kind":"choice","options":["Now","Later"]},"actions":[{"id":"choose","label":"Review choice","surfaces":["ios"]}]}}"#.utf8)
            },
            answer: { data in
                let packet = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                received = !withdrawn() && packet?["action"] as? String == (permission ? "reject_once" : "choose")
                if let fixture {
                    var sent = (try? Data(contentsOf: fixture.sent)) ?? Data()
                    let correct = received && packet?["request_id"] as? String == id && packet?["value"] as? String == "Now"
                    sent.append(contentsOf: (correct ? id : "invalid").utf8)
                    try sent.write(to: fixture.sent, options: .atomic)
                }
                throw URLError(.timedOut)
            },
            receipt: { request in
                guard received, request == saved else { throw URLError(.badServerResponse) }
                return Data(#"{"request_id":"\#(request)","disposition":"applied"}"#.utf8)
            },
            remembered: { saved }, remember: { saved = $0 }, pending: fixture?.index)
        return PairedSessionQuestion(locator: locator, session: task.id, channel: channel, current: { true })
    }
}
#endif
