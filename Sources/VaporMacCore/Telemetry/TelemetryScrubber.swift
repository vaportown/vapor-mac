// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// Removes personal data and secrets from crash text before it can leave the device (C2).
public enum TelemetryScrubber {
    /// C2 caps an exception message at 1 KB.
    public static let messageLimit = 1024

    // Patterns run in order: whole URLs first (they can carry userinfo, tokens, and paths),
    // and JWTs before the generic `token=` rule so a bare JWT is caught too.
    private static let patterns: [(String, String)] = [
        (#"(?i)\b[a-z][a-z0-9+.\-]*://[^\s"'<>]+"#, "[url]"),
        (#"(?i)bearer\s+[A-Za-z0-9._~+/=\-]+"#, "Bearer <redacted>"),
        (#"eyJ[A-Za-z0-9_\-]+\.[A-Za-z0-9_\-]+\.[A-Za-z0-9_\-]+"#, "<jwt>"),
        (#"\bsk-[A-Za-z0-9_\-]{8,}"#, "sk-<redacted>"),
        (#"\b(?:AKIA|ASIA)[A-Z0-9]{16}\b"#, "<aws-key>"),
        (#"(?i)(aws_secret_access_key|aws_session_token)(\s*[=:]\s*)\S+"#, "$1$2<redacted>"),
        (#"(?i)\b(token|access_token|refresh_token|password|passwd|secret|api_key|apikey)=[^&\s"']+"#, "$1=<redacted>"),
        (#"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#, "<email>"),
        // Any absolute or home-relative path, so no folder or account name leaves the device.
        (#"(?<![\w.:/~])(?:~/|/)[^\s"'<>:]+"#, "[path]"),
    ]

    public static func scrub(_ text: String, limit: Int = messageLimit) -> String {
        var result = text
        // Crash text is scrubbed a few times per launch at most, so the patterns compile per call.
        for (pattern, template) in patterns {
            // The patterns are constants; a typo is a programming error caught by the tests.
            guard let regex = try? NSRegularExpression(pattern: pattern) else {
                assertionFailure(pattern)
                return ""
            }
            let range = NSRange(result.startIndex..., in: result)
            result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: template)
        }
        return truncate(result, bytes: limit)
    }

    /// A binary's name with any folder removed.
    public static func moduleName(_ raw: String) -> String {
        let name = raw.split(separator: "/").last.map(String.init) ?? raw
        return truncate(scrub(name), bytes: 128)
    }

    static func truncate(_ text: String, bytes limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        var out = ""
        var used = 0
        for character in text {
            let size = String(character).utf8.count
            if used + size > limit { break }
            out.append(character)
            used += size
        }
        return out
    }
}
