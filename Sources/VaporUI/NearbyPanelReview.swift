// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import CryptoKit
import Foundation
import SwiftUI
import VaporMacCore

/// Keep the session, login, and layout purpose bound to each one-time code.
// spec[impl field.agent.tabs+2] spec[impl session.live.revocation]
public enum NearbyPanelReview {
    public static let prefix = "vapor-session-tabs-v1:"

    public static func binding(_ scope: SharedChapterScope, subject: FieldSubject, owner: String?) throws -> Data {
        guard subject.kind == .session, let host = subject.host else { throw CocoaError(.fileReadNoPermission) }
        let identity = try scope.binding(owner: owner)
        let bytes = try JSONEncoder().encode([identity, Data(host.utf8), Data(subject.id.utf8), Data(subject.project.utf8)])
        let key = Data(SHA256.hash(data: bytes))
        return Data(SHA256.hash(data: Data(prefix.utf8) + key))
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

    @MainActor package static func page(_ panel: ConversationPanel, subject: FieldSubject,
                                        current: () -> Bool, fresh: () async throws -> ConversationPanel) async throws -> Data {
        guard current(), !Task.isCancelled, try await fresh() == panel, current(), !Task.isCancelled else {
            throw CancellationError()
        }
        return try NearbyPanelLayout(panel, for: subject).encoded()
    }

    /// Captured on the actual tap. A redraw must never silently move the
    /// review to a different session or replace a newly edited arrangement.
    @MainActor public final class Destination: Identifiable {
        public nonisolated let id = UUID()
        public let replacing: Int
        public let current: @MainActor () -> Bool
        fileprivate let fits: @MainActor (NearbyPanelLayout) -> Bool
        fileprivate let apply: @MainActor (NearbyPanelLayout) -> Bool

        package init(replacing: Int, current: @escaping @MainActor () -> Bool,
                     fits: @escaping @MainActor (NearbyPanelLayout) -> Bool,
                     apply: @escaping @MainActor (NearbyPanelLayout) -> Bool) {
            self.replacing = replacing
            self.current = current
            self.fits = fits
            self.apply = apply
        }
    }

    @MainActor @Observable public final class Reader {
        private let destination: Destination
        private let bytes: Data
        public let layout: NearbyPanelLayout
        public private(set) var checking = false
        private var closed = false
        private var busy = false

        public init(_ data: Data, destination: Destination) throws {
            layout = try NearbyPanelLayout(data: data)
            self.destination = destination
            bytes = data
        }

        public var fits: Bool { destination.fits(layout) }
        public var canAccept: Bool {
            !closed && !checking && destination.current() && fits && (!layout.tabs.isEmpty || destination.replacing > 0)
        }

        public func accept() {
            if canAccept { checking = true }
        }

        public func close() { closed = true }

        public func update(current: () -> Bool, page: () async throws -> Data) async throws -> Bool {
            func valid() -> Bool { !closed && !Task.isCancelled && current() && destination.current() }
            guard valid(), !busy else { throw CancellationError() }
            busy = true
            defer { busy = false }
            // If the person tapped while a background check was waiting for
            // the Mac, require a new read initiated after that tap.
            let approved = checking
            guard try await page() == bytes, valid() else { throw CancellationError() }
            guard approved else { return false }
            closed = true
            guard fits, destination.apply(layout) else { throw CancellationError() }
            return true
        }
    }
}

/// Both peers show the same ordered list and selection. The title and
/// app are separate so a duplicate kind cannot disguise what will open.
public struct NearbyPanelContents: View {
    let layout: NearbyPanelLayout

    public init(_ layout: NearbyPanelLayout) { self.layout = layout }

    public var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if layout.tabs.isEmpty {
                Text("No built-in tabs are open on the Mac.")
            }
            ForEach(Array(layout.tabs.enumerated()), id: \.offset) { index, tab in
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: "\(index + 1). \(tab.title)")
                        .fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: [tab.name, tab.pinned ? "Pinned" : "Unpinned",
                                    layout.focus == index ? "Selected" : nil].compactMap { $0 }.joined(separator: " · "))
                        .foregroundStyle(VaporTheme.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("vapor.layout.item.\(index)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

#if os(macOS)
package typealias PanelLayoutSharing = @MainActor (FieldSubject, NearbyPanelLayout, ConversationPanel, ConversationPanelSource,
                                                    @escaping @MainActor () -> Bool) -> AnyView

package extension EnvironmentValues {
    @Entry var panelLayoutSharing: PanelLayoutSharing?
}
#endif
