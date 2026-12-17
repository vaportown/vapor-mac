// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(iOS)
import CryptoKit
import Foundation
import VaporCoreBindings

extension PairedSessionQuestion {
    /// Hold a witness of the signed-in device, never a second copy of the bearer.
    /// The service verifies recipient, pairing and grant at each SDK request.
    public static func open(code: String, host: String, session: String, deviceCredential: String,
                            current: @escaping @MainActor () -> Bool) throws -> PairedSessionQuestion {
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
            }
        )
        return PairedSessionQuestion(locator: locator, session: session, channel: channel, current: current)
    }
}
#endif

#if DEBUG && targetEnvironment(simulator) && os(iOS)
extension PairedSessionQuestion {
    /// Dedicated simulator journey. No camera, saved identifier, network, or Keychain access.
    public static func synthetic(host: String, session: String, permission: Bool = false,
                                 withdrawn: @escaping @MainActor () -> Bool = { false }) throws -> PairedSessionQuestion {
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
                    return Data(#"""
                    {"id":"ntf_review","session_id":"studio-build","state":"open","updated":"2026-12-17T10:00:00.000Z",
                     "title":"Edit **plan.md**?","body":"Update the [release](plan) section.","detail":"Write `plan.md`",
                     "request":{"answer_path":"mailbox","answer":{"kind":"approval"},"actions":[
                       {"id":"allow_once","label":"Allow once","surfaces":["ios"]},
                       {"id":"reject_once","label":"Reject once","surfaces":["ios"]}]}}
                    """#.utf8)
                }
                return Data(#"{"id":"ntf_review","session_id":"studio-build","title":"When should I run the tests?","state":"open","updated":"2026-12-17T10:00:00.000Z","request":{"answer_path":"mailbox","answer":{"kind":"choice","options":["Now","Later"]},"actions":[{"id":"choose","label":"Review choice","surfaces":["ios"]}]}}"#.utf8)
            },
            answer: { data in
                let packet = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                received = !withdrawn() && packet?["action"] as? String == (permission ? "reject_once" : "choose")
                throw URLError(.timedOut)
            },
            receipt: { request in
                guard received, request == saved else { throw URLError(.badServerResponse) }
                return Data(#"{"request_id":"\#(request)","disposition":"applied"}"#.utf8)
            },
            remembered: { saved }, remember: { saved = $0 })
        return PairedSessionQuestion(locator: locator, session: session, channel: channel, current: { true })
    }
}
#endif
