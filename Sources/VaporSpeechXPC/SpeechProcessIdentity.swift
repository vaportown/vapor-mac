// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Darwin
import MachO
import VaporSpeechCore

// What the app and its speech service each resolve about themselves, the same way on both
// sides, so the app can check the service's `welcome`: the recordings' data root (from the
// password database), the real path of a running image, and the audit session.

public enum SpeechProcessIdentity {
    /// The bundle-relative path of the service's executable inside the app.
    public static let serviceExecutableInApp = "Contents/XPCServices/VaporSpeech.xpc/Contents/MacOS/VaporSpeech"

    /// `path` with every link resolved, or nil when it does not exist.
    public static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// The real path of this process's running image, from `_NSGetExecutablePath`.
    public static func executable() -> String? {
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        var buffer = [CChar](repeating: 0, count: Int(size) + 1)
        guard _NSGetExecutablePath(&buffer, &size) == 0 else { return nil }
        return realPath(String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
    }

    /// This process's audit session id, from `getaudit_addr` (no Security framework).
    public static func auditSession() -> Int64? {
        var info = auditinfo_addr()
        guard getaudit_addr(&info, Int32(MemoryLayout<auditinfo_addr>.size)) == 0 else { return nil }
        return Int64(info.ai_asid)
    }

    /// The service's identity as it names it in `welcome`; nil when any part cannot be read.
    public static func service() -> SpeechServiceIdentity? {
        guard let dataRoot = SpeechDataRoot.path(uid: getuid()), let executable = executable(), let session = auditSession()
        else { return nil }
        return SpeechServiceIdentity(host: .xpc, dataRoot: dataRoot, executable: executable, auditSession: session)
    }

    /// What the app expects the service in the bundle at `bundlePath` to name; nil when any
    /// part cannot be read, which the app treats as a mismatch.
    public static func expectedService(bundlePath: String) -> SpeechServiceIdentity? {
        let path = bundlePath.hasSuffix("/") ? bundlePath + serviceExecutableInApp : bundlePath + "/" + serviceExecutableInApp
        guard let dataRoot = SpeechDataRoot.path(uid: getuid()), let executable = realPath(path), let session = auditSession()
        else { return nil }
        return SpeechServiceIdentity(host: .xpc, dataRoot: dataRoot, executable: executable, auditSession: session)
    }
}
