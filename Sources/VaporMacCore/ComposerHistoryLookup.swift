// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// A cursor belongs to the exact request that produced it, even if a hybrid query used only text.
public struct ComposerHistoryLookup: Sendable {
    public typealias Loader = @MainActor (ComposerHistoryFilter, String?) async throws -> ComposerHistoryPage
    public let page: ComposerHistoryPage
    public let requestedMeaning: Bool

    @MainActor public static func read(_ filter: ComposerHistoryFilter, cursor: String?, load: Loader,
                                       preview: (ComposerHistoryPage) -> Void) async throws -> Self {
        guard cursor == nil, filter.similarMeaning, !filter.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return try await Self(page: load(filter, cursor), requestedMeaning: filter.similarMeaning)
        }
        var lexical = filter
        lexical.similarMeaning = false
        let initial = try? await load(lexical, nil)
        try Task.checkCancellation()
        if let initial { preview(initial) }
        do {
            let ranked = try await load(filter, nil)
            try Task.checkCancellation()
            return Self(page: ranked, requestedMeaning: true)
        } catch {
            try Task.checkCancellation()
            guard initial != nil else { throw error }
            // Recheck admission and any withdrawals after a slow or failed model request.
            return try await Self(page: load(lexical, nil), requestedMeaning: false)
        }
    }
}
