// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// A tab can reopen one offer on its mounted reader. A Mac can reuse the same
/// metadata and frame numbers after a reconnect, so bind the tap to this visit.
public struct PhonePanelOffer: Equatable, Identifiable, Sendable {
    package let app: ConversationPanel.App
    public let title: String
    public let detail: String
    package let action: String
    private let subject: FieldSubject
    private let file: NearbyFilePreview.Offer?
    private let current: @MainActor @Sendable () -> Bool
    private let presentation: UUID
    private let show: @MainActor @Sendable () -> Void
    public var id: UUID { presentation }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.subject == rhs.subject && lhs.app == rhs.app && lhs.presentation == rhs.presentation
    }

    @MainActor public init?(links: NearbyReading.Reader, files: NearbyFilePreview.Reader, subject: FieldSubject,
                            current: @escaping @MainActor @Sendable () -> Bool) {
        guard subject.kind == .session, let host = subject.host, !host.isEmpty else { return nil }
        self.subject = subject
        file = files.offer
        switch (links.offer, files.available) {
        case (.some(let article), false):
            app = .links
            title = article.title
            detail = article.site
            action = "Read shared link"
            presentation = links.presentation
            self.current = { [weak links, weak files, presentation] in
                guard let links, let files, links.presentation == presentation, links.offer != nil,
                      !files.available else { return false }
                return current()
            }
            show = { [weak links] in links?.open() }
        case (nil, true):
            app = .files
            if let file = files.offer {
                title = file.name ?? file.label
                let size = ByteCountFormatter.string(fromByteCount: Int64(file.bytes), countStyle: .file)
                detail = file.name == nil ? size : file.label + " · " + size
                action = "Preview shared file"
            } else {
                title = "Shared folder"
                detail = "Read only"
                action = "Browse shared folder"
            }
            presentation = files.presentation
            self.current = { [weak links, weak files, presentation] in
                guard let files, let links, files.presentation == presentation, files.available,
                      links.offer == nil else { return false }
                return current()
            }
            show = { [weak files] in files?.open() }
        default:
            return nil
        }
        guard current() else { return nil }
    }

    /// A preference may survive its child view until the next layout pass.
    /// Recheck the session before displaying its title or accepting a tap.
    @MainActor package func visible(in expected: FieldSubject) -> Self? {
        subject == expected && current() ? self : nil
    }

    @MainActor public func open(in expected: FieldSubject) -> Bool {
        guard visible(in: expected) != nil else { return false }
        show()
        return true
    }

    // Matching the reference only enables the action. No block can be
    // requested until the person taps and the same offer is revalidated.
    @MainActor package func permits(_ image: ForumImage, in expected: FieldSubject) -> Bool {
        visible(in: expected) != nil && file?.matches(image, in: expected) == true
    }

    @MainActor package func open(_ image: ForumImage, in expected: FieldSubject) -> Bool {
        guard permits(image, in: expected) else { return false }
        show()
        return true
    }

    @MainActor package func matches(_ files: NearbyFilePreview.Reader) -> Bool {
        current() && app == .files && files.presentation == presentation && files.expanded && files.content != nil
    }
}
