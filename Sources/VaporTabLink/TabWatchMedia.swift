// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if compiler(>=6.2) && canImport(CryptoKit) && canImport(VideoToolbox)
import CryptoKit
import Foundation

/// One open, authenticated host view key. A pulse proves liveness independently
/// of the video stream. It cannot authorize an opening or extend its lifetime.
// spec[ref view.remote.biometric-presence+2]
// spec[ref view.browser.embedded]
struct TabWatchMedia {
    let connection: TabWatchConnection
    let binding: Data
    private let key: P256.Signing.PublicKey

    init(_ connection: TabWatchConnection, offer: TabWatchOffer, hostKey: Data) throws {
        self.connection = connection
        key = try Pins.key(hostKey)
        let target = connection.target
        let peer = target.peer
        let context = peer.context
        binding = digest(transcript("watch-binding",
            Data(context.ownerID.utf8), Data(context.hostID.utf8),
            Data(context.hostDeviceID.utf8), Data(context.deviceID.utf8),
            peer.hostPublicKey, peer.viewerPublicKey, Data(target.visit.uuidString.utf8),
            target.session, target.tab, target.handoff, target.page.task, target.page.document,
            target.page.profile, Data(target.origin.utf8), Data(connection.id.uuidString.utf8),
            connection.view, offer.challenge, offer.viewerKey, hostKey,
            connection.offerFingerprint, connection.answerFingerprint, connection.payloadDigest))
    }

    func pulse(_ nonce: Data) -> Data {
        transcript("watch-pulse", binding, nonce)
    }

    func picture(_ nonce: Data, revision: UInt64, timestamp: UInt32, annexB: Data) -> Data {
        transcript("watch-picture", binding, nonce, bytes(revision), bytes(timestamp), digest(annexB))
    }

    func check(_ signature: Data, for nonce: Data) throws {
        try Pins.verify(signature, for: pulse(nonce), by: key)
    }

    /// Only the SRTP receiver supplies the timestamp. It can wrap through zero.
    /// The signed revision determines picture ordering.
    func verify(_ frame: TabWatchPicture, pulse: Data) throws -> UInt64 {
        guard frame.connection == connection else { throw TabLinkError.unauthorized }
        guard (6...2_097_152).contains(frame.annexB.count) else { throw TabLinkError.invalid }
        var metadata = Reader(frame.metadata)
        let revision = try metadata.number(UInt64.self)
        let signature = try metadata.rest(limit: 72)
        let statement = picture(pulse, revision: revision, timestamp: frame.timestamp, annexB: frame.annexB)
        try Pins.verify(signature, for: statement, by: key)
        return revision
    }
}
#endif
