// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import Darwin

/// Reports how the kernel accepted this process's code signature, for `Vapor --launch-check`.
enum LaunchCheck {
    /// `CS_OPS_STATUS` from `<sys/codesign.h>`.
    private static let statusOperation: UInt32 = 0
    /// `CS_ENTITLEMENTS_VALIDATED`: every claimed entitlement is authorised by the signature or profile.
    private static let entitlementsValidated: UInt32 = 0x4000

    private typealias CodeSigningOperation =
        @convention(c) (pid_t, UInt32, UnsafeMutableRawPointer?, Int) -> Int32

    static func codeSigningStatus() -> String {
        // `csops` is exported by libSystem but has no Swift declaration; look it up at run time.
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "csops") else {
            return "cs_flags=unavailable"
        }
        let csops = unsafeBitCast(symbol, to: CodeSigningOperation.self)
        var flags: UInt32 = 0
        guard csops(getpid(), statusOperation, &flags, MemoryLayout<UInt32>.size) == 0 else {
            return "cs_flags=unavailable"
        }
        let validated = flags & entitlementsValidated != 0 ? "yes" : "no"
        return "cs_flags=0x\(String(flags, radix: 16)) entitlements_validated=\(validated)"
    }
}
#endif
