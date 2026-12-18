// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CryptoKit
import Foundation
import Observation
import VaporMacCore

/// The code carries only a random key and expiry. The peers separately resolve
/// the same owner, host, session incarnation and project before they connect.
// spec[impl app.panel.custom] spec[impl session.live.revocation]
public enum NearbyAppDesign {
    public static func binding(_ scope: SharedChapterScope, subject: FieldSubject, owner: String?) throws -> Data {
        guard subject.kind == .session, let host = subject.host else { throw CocoaError(.fileReadNoPermission) }
        let identity = try scope.binding(owner: owner)
        let bytes = try JSONEncoder().encode([identity, Data(host.utf8), Data(subject.id.utf8), Data(subject.project.utf8)])
        return Data(SHA256.hash(data: bytes))
    }

    /// Reject an in-flight page if the login or the selected visit has
    /// changed, including the initial page shown before any approval.
    @MainActor public static func verifiedPage(_ expected: String, token: () -> String?,
                                                current: () -> Bool, receive: () async throws -> Data) async throws -> Data {
        func valid() -> Bool { !Task.isCancelled && current() && SessionIdentity.same(token(), expected) }
        guard valid() else { throw CancellationError() }
        let bytes = try await receive()
        guard valid() else { throw CancellationError() }
        return bytes
    }

    /// The encrypted response is one design. Keep the host's tab ID, pin state,
    /// other tabs and local library out of it. A stable reference binds retries
    /// to this suggestion, even if an agent reuses a nonce in another tab.
    private static func encode(id: String, title: String, target: String) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(["id": id, "title": title, "app": "custom", "target": target])
    }

    package static func read(_ bytes: Data, for subject: FieldSubject) throws -> PanelAppProposal {
        guard subject.kind == .session, bytes.count <= 1024 else { throw CocoaError(.fileReadCorruptFile) }
        let tab = try JSONDecoder().decode(ConversationPanel.Tab.self, from: bytes)
        guard let proposal = PanelAppProposal(subject: subject, tab: tab),
              tab.id.utf8.count == 64, tab.id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              try encode(id: tab.id, title: proposal.title, target: proposal.target) == bytes
        else { throw CocoaError(.fileReadCorruptFile) }
        return proposal
    }

    /// Reject stale approvals even if the person sees a replacement with the
    /// same title. Every request, including the last one before saving, checks
    /// the approved panel on the Mac again.
    @MainActor package static func page(_ proposal: PanelAppProposal, panel: ConversationPanel,
                                        current: () -> Bool, fresh: () async throws -> ConversationPanel) async throws -> Data {
        guard proposal.subject.kind == .session, current(), !Task.isCancelled,
              panel.contains(proposal),
              try await fresh() == panel, current(), !Task.isCancelled else { throw CancellationError() }
        let reference = try JSONEncoder().encode([proposal.target, proposal.tabID])
        let id = SHA256.hash(data: reference).map { String(format: "%02x", $0) }.joined()
        return try encode(id: id, title: proposal.title, target: proposal.target)
    }

    /// No app data goes back to the sender. The same read-only request checks
    /// withdrawal while the person is deciding and just before each action.
    @MainActor @Observable public final class Reader {
        public enum Phase: Equatable {
            case suggested, checking, ready, creating, unavailable, saved, closed
        }

        private let proposal: PanelAppProposal
        private let client: any NativeAppsServing
        private var revision: UInt64?
        private var busy = false
        public private(set) var phase = Phase.suggested

        public var title: String { proposal.title }
        public var layout: String { proposal.layout.label }
        public var fields: String {
            (["Title"] + proposal.fields.map { $0 == .author ? "Author (you)" : $0.label }).joined(separator: ", ")
        }

        public init(_ bytes: Data, for subject: FieldSubject, client: any NativeAppsServing = NativeAppsClient()) throws {
            proposal = try NearbyAppDesign.read(bytes, for: subject)
            self.client = client
        }

        public func review() {
            guard phase == .suggested || phase == .unavailable || phase == .saved else { return }
            phase = .checking
        }

        public func create() {
            if phase == .ready { phase = .creating }
        }

        public func close() {
            phase = .closed
            revision = nil
        }

        /// Capture the action before the read. A tap during a background
        /// refresh must wait for its own fresh answer from the Mac.
        public func update(current: () -> Bool, page: () async throws -> Data,
                           pin: (NativeApp) -> Bool) async throws -> Bool {
            func active() -> Bool { phase != .closed && !Task.isCancelled && current() }
            guard active() else { close(); throw CancellationError() }
            guard !busy else { throw CancellationError() }
            busy = true
            defer { busy = false }
            let action = phase
            do {
                let bytes = try await page()
                guard active(), try NearbyAppDesign.read(bytes, for: proposal.subject) == proposal
                else { throw CancellationError() }
            } catch {
                close()
                throw error
            }
            do {
                if action == .checking {
                    let snapshot = try await client.perform(.list, revision: nil)
                    guard active() else { throw CancellationError() }
                    revision = snapshot.revision
                    phase = .ready
                } else if action == .creating, let revision {
                    self.revision = nil
                    let snapshot = try await client.perform(.createFromTab(proposal), revision: revision)
                    guard active(), let id = proposal.installation(in: snapshot) else { throw CancellationError() }
                    let latest = try await client.perform(.list, revision: nil)
                    guard active(), proposal.stillInstalled(snapshot, in: latest),
                          let app = latest.app(id) else { throw CancellationError() }
                    guard pin(app) else { phase = .saved; return false }
                    close()
                    return true
                }
            } catch {
                guard active() else { close(); throw CancellationError() }
                phase = .unavailable
            }
            return false
        }
    }
}
