// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(iOS)
import CryptoKit
import Foundation
import VaporCoreBindings

/// Opens one request for the currently signed-in phone. Each read and confirmed answer
/// goes through the SDK's fixed-purpose endpoint with the same device identity.
public enum PairedNotificationDevice {
    @MainActor
    public static func open(locatorJSON: Data) throws -> PairedNotificationAccess {
        let locator = try PairedNotificationLocator.read(locatorJSON)
        let tokens = KeychainTokenStore()
        guard let credential = try tokens.loadIfAvailable() else { throw PairedNotificationError.unavailable }
        let witness = SHA256.hash(data: Data(credential.utf8))
        let receiptKey = NotificationFormAccess.deviceReceiptKey(defaults: .standard)
        let principal = receiptKey(Data(witness))
        let scope = receiptKey(Data((locator.scope + "|" + principal).utf8))
        // Each personally confirmed request stores one 32-byte identifier. Direct key lookup
        // avoids loading a list of other devices, grants, or historical answers.
        let store = KeychainTokenStore(service: "town.vapor.reviewed-notification-receipt", account: scope)
        @Sendable func current() throws -> String {
            try Task.checkCancellation()
            guard let now = try tokens.loadIfAvailable(), SHA256.hash(data: Data(now.utf8)) == witness else {
                throw PairedNotificationError.principalChanged
            }
            return now
        }
        @Sendable func checked(_ action: (String) async throws -> Data) async throws -> Data {
            let result = try await action(current())
            _ = try current()
            return result
        }
        return PairedNotificationAccess(
            locator: locator, principalWitness: principal, receiptKey: receiptKey,
            readForm: {
                try await checked { try await showPairedNotification(deviceCredential: $0, locatorJson: locatorJSON) }
            },
            sendAnswer: { input in
                try await checked { try await answerPairedNotification(deviceCredential: $0, locatorJson: locatorJSON, submissionJson: input) }
            },
            readStatus: { id in
                try await checked { try await pairedNotificationReceipt(deviceCredential: $0, locatorJson: locatorJSON, requestId: id) }
            },
            remembered: {
                _ = try current()
                guard let id = try store.loadIfAvailable() else { return nil }
                guard PairedNotificationLocator.receiptID(id) else { throw PairedNotificationError.unavailable }
                return id
            },
            remember: { id in
                _ = try current()
                guard PairedNotificationLocator.receiptID(id) else { throw PairedNotificationError.unavailable }
                if let original = try store.loadIfAvailable() {
                    guard original == id else { throw PairedNotificationError.unavailable }
                } else {
                    try store.save(token: id)
                }
            }
        )
    }
}
#endif
