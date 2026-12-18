// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if compiler(>=6.2) && canImport(CryptoKit)
import Foundation

/// Values issued by the Browser for the held tab. Navigation, even to the
/// same URL, retires the document. Each authenticated picture names its page.
struct TabWatchPage: Equatable, Sendable {
    let task, document, profile: Data

    init(task: String, document: String, profile: String) throws {
        for id in [task, document, profile] {
            guard (1...256).contains(id.utf8.count), id != "*",
                  !id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            else { throw TabLinkError.invalid }
        }
        self.task = Data(task.utf8)
        self.document = Data(document.utf8)
        self.profile = Data(profile.utf8)
    }
}

/// The app supplies an independent snapshot of its foreground selection.
/// It must clear the snapshot on withdrawal or loss of the original live row,
/// including a changed project, provider, native conversation or process.
/// Selecting that row again starts a new visit, even in the same account.
// spec[ref view.browser.pin]
struct TabWatchVisit: Sendable {
    struct Selection: Equatable, Sendable {
        let accountVisit, visit: UUID
        let peer: TabPeer
        let session, task, tab, request: Data
        let createdAt: UInt64

        init(accountVisit: UUID, visit: UUID, peer: TabPeer, owner: String, host: String,
             session: String, task: String, createdAt: UInt64, tab: String, request: String) throws {
            guard owner.utf8.elementsEqual(peer.context.ownerID.utf8),
                  host.utf8.elementsEqual(peer.context.hostID.utf8), host != "*",
                  [session, task, tab].allSatisfy({ (1...256).contains($0.utf8.count) && $0 != "*" }),
                  request.utf8.count == 64
            else { throw TabLinkError.unauthorized }
            self.accountVisit = accountVisit
            self.visit = visit
            self.peer = peer
            self.session = Data(session.utf8)
            self.task = Data(task.utf8)
            self.createdAt = createdAt
            self.tab = Data(tab.utf8)
            self.request = Data(request.utf8)
        }
    }

    let target: TabWatchTarget
    let original: Selection
    let current: @Sendable () -> Selection?

    /// Check the exact UUID spelling used by Browser before requesting presence.
    /// A session summary supplies only a digest and cannot authorize a page.
    func admits(_ authenticated: TabWatchTarget?) -> Bool {
        guard authenticated == target, original == current(), original.peer == target.peer,
              original.visit == target.visit, original.session == target.session,
              original.task == target.page.task, original.tab == target.tab,
              let handoff = String(data: target.handoff, encoding: .utf8),
              UUID(uuidString: handoff)?.uuidString.utf8.elementsEqual(target.handoff) == true else { return false }
        let bytes = Data("vapor.browser.request.v1:".utf8) + target.handoff
        let hex = digest(bytes).map { String(format: "%02x", $0) }.joined()
        return original.request.elementsEqual(hex.utf8)
    }
}
#endif
