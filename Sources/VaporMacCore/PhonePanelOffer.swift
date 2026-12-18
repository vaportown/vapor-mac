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
    private let presentation: UUID
    private let show: @MainActor @Sendable () -> Bool
    public var id: UUID { presentation }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.app == rhs.app && lhs.presentation == rhs.presentation
    }

    @MainActor public init?(links: NearbyReading.Reader, files: NearbyFilePreview.Reader) {
        switch (links.offer, files.available) {
        case (.some(let article), false):
            app = .links
            title = article.title
            detail = article.site
            action = "Read shared link"
            presentation = links.presentation
            show = { [weak links, weak files, presentation] in
                guard let links, let files, links.presentation == presentation, links.offer != nil,
                      !files.available else { return false }
                links.open()
                return true
            }
        case (nil, true):
            app = .files
            if let file = files.offer {
                title = file.label
                detail = ByteCountFormatter.string(fromByteCount: Int64(file.bytes), countStyle: .file)
                action = "Preview shared file"
            } else {
                title = "Shared folder"
                detail = "Read only"
                action = "Browse shared folder"
            }
            presentation = files.presentation
            show = { [weak links, weak files, presentation] in
                guard let files, let links, files.presentation == presentation, files.available,
                      links.offer == nil else { return false }
                files.open()
                return true
            }
        default:
            return nil
        }
    }

    @MainActor public func open() -> Bool { show() }

    @MainActor package func matches(_ files: NearbyFilePreview.Reader) -> Bool {
        app == .files && files.presentation == presentation && files.expanded && files.content != nil
    }
}
