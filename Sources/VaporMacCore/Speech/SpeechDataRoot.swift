// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The recordings' data root, resolved from the password database's home folder for a user id,
/// never from `HOME`, `NSHomeDirectory()`, or `FileManager`, which the environment can move.
/// The speech service names it in its `welcome` and the app resolves it the same way to
/// compare: it is only compared, never handed to a file system. It lives outside the capture
/// code, which finds no folder by itself.
public enum SpeechDataRoot {
    /// The data root under a home folder.
    public static let suffix = "/Library/Application Support/Vapor/Recordings"
    /// The longest data root resolved.
    public static let maxBytes = 1_024

    /// The data root for `uid`, or nil when the password database gives no absolute home.
    public static func path(uid: uid_t, lookup: (uid_t) -> String? = passwordHome) -> String? {
        guard let found = lookup(uid), found.hasPrefix("/") else { return nil }
        var home = Substring(found)
        // One spelling of the folder, however many slashes end it.
        while home.hasSuffix("/") { home = home.dropLast() }
        let root = home + suffix
        return root.utf8.count <= maxBytes ? String(root) : nil
    }

    /// The home folder `getpwuid_r` gives for `uid`.
    public static func passwordHome(_ uid: uid_t) -> String? {
        var entry = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: 4_096)
        let status = buffer.withUnsafeMutableBufferPointer { getpwuid_r(uid, &entry, $0.baseAddress!, $0.count, &result) }
        guard status == 0, result != nil, let directory = entry.pw_dir else { return nil }
        return String(cString: directory)
    }
}
