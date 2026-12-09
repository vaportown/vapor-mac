#if os(macOS)
import Darwin

/// Reports how the kernel accepted this process's code signature, for `Vapor --launch-check`.
enum LaunchCheck {
    /// `CS_OPS_STATUS` from `<sys/codesign.h>`.
    private static let statusOperation: UInt32 = 0
    /// `CS_ENTITLEMENTS_VALIDATED`: every claimed entitlement is authorised by the signature or profile.
    private static let entitlementsValidated: UInt32 = 0x4000

    static func codeSigningStatus() -> String {
        var flags: UInt32 = 0
        guard csops(getpid(), statusOperation, &flags, MemoryLayout<UInt32>.size) == 0 else {
            return "cs_flags=unavailable"
        }
        let validated = flags & entitlementsValidated != 0 ? "yes" : "no"
        return "cs_flags=0x\(String(flags, radix: 16)) entitlements_validated=\(validated)"
    }
}

@_silgen_name("csops")
private func csops(_ pid: pid_t, _ operation: UInt32, _ buffer: UnsafeMutableRawPointer?, _ size: Int) -> Int32
#endif
