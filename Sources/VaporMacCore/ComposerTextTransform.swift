// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// Extensions may request only these user-triggered local edits. Draft contents stay in the composer.
public enum ComposerTextTransform: String, CaseIterable, Sendable {
    case trim = "composer.trim"
    case quote = "composer.quote"
    case bullets = "composer.bullets"

    public func apply(to draft: String) -> String {
        switch self {
        case .trim: return draft.trimmingCharacters(in: .whitespacesAndNewlines)
        case .quote, .bullets:
            let prefix = self == .quote ? "> " : "- "
            return draft.components(separatedBy: "\n").map { prefix + $0 }.joined(separator: "\n")
        }
    }
}
