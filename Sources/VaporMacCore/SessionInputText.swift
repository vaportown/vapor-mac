// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

public enum SessionInputText {
    // Match vapor_proto::session_input::valid_text, including scalar prefixes
    // and byte limits. Never silently strip part of a pasted instruction.
    public static let byteLimit = 500
    public static func fits(_ text: String) -> Bool { text.utf8.prefix(byteLimit + 1).count <= byteLimit }

    public static func valid(_ text: String) -> Bool { correction(for: text) == nil }

    public static func correction(for text: String) -> String? {
        let scalars = text.unicodeScalars
        guard let first = scalars.first else { return "Enter a reply." }
        guard fits(text) else { return "Shorten the reply to \(byteLimit) bytes." }
        if "/!#".unicodeScalars.contains(first) || text.utf8.starts(with: "Vapor:".utf8) {
            return "Run commands in the terminal."
        }
        for scalar in scalars {
            switch scalar {
            case "@": return "Remove @ or use the terminal."
            case "\r", "\n", "\u{85}", "\u{2028}", "\u{2029}": return "Keep the reply on one line."
            default: break
            }
            switch scalar.properties.generalCategory {
            case .control, .format: return "Remove hidden characters or use the terminal."
            default: break
            }
        }
        if first.properties.isWhitespace { return "Remove the space at the start." }
        if scalars.last?.properties.isWhitespace == true { return "Remove the space at the end." }
        return nil
    }
}
