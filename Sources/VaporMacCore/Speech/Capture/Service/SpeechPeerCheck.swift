import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if os(macOS)
import Security
#endif

// Who may speak on the speech socket: only the app, proven by its code signature. Each
// connection's peer is checked before anything is read from it or sent to it. On the Mac the
// check takes the peer's audit token from the socket (`LOCAL_PEERTOKEN`), which names the
// exact process even if its process id is reused, asks the system for that process's code,
// and checks it against the app's designated requirement (team and bundle id). Any error on
// the way refuses: a token that cannot be read, code the system cannot find, a requirement
// that does not compile, or a signature that does not satisfy it. Then, from the running
// code's signing information, the peer must run with the hardened runtime, must not be under
// a debugger, must hold none of the entitlements that let other code into it, and must be a
// build no older than the service's own. Any of these unreadable refuses too. Where there is
// no such check (Linux), every peer is refused.
//
// This proves which program is at the other end. It does not prove which entry of that
// program: every entry of the same signed binary passes, `--dictate-prompt` started from a
// terminal and the marketing and snapshot renders included. What keeps those from the
// recording is the protocol: only the capability's `hello` makes a first app, only an
// orphaned recording takes an `attach` without the attached app's session secret, and those
// entries hold neither. It does not prove that the person, rather than a program driving the
// app's interface, asked for what the app sends.
//
// The app checks the service the same way before it sends `hello`
// (`SpeechServicePeerCheck`): the peer must be the child it started, and must satisfy the
// same requirement.

/// Whether a peer is the app.
public enum PeerVerdict: Sendable, Equatable {
    case app
    case refused(PeerRefusal)
}

/// Why a peer was refused.
public enum PeerRefusal: Sendable, Equatable {
    /// The peer runs as another user.
    case otherUser
    /// The peer's credentials or audit token could not be read.
    case noCredentials(Int32)
    /// The requirement did not compile.
    case requirementInvalid(Int32)
    /// The system found no code for the peer.
    case noCode(Int32)
    /// The peer's code does not satisfy the requirement (unsigned, signed by someone else, or
    /// another program).
    case notTheApp(Int32)
    /// This platform has no code-signature check.
    case unsupported
    /// The peer's signing information could not be read, or lacks a field the check needs.
    case signingUnreadable(Int32)
    /// The peer does not run with the hardened runtime.
    case noHardenedRuntime
    /// The peer's running code is not valid, or is under a debugger.
    case debugged
    /// The peer holds an entitlement that lets other code into it.
    case openEntitlement(String)
    /// The peer is an older build than the service.
    case buildTooOld
    /// The service's peer is not the child the app started.
    case notTheChild
    /// The service held its most connections, so the peer was closed before any check.
    case notChecked
}

/// What the system says about a peer's running code. Nil fields could not be read.
public struct PeerSigningFacts: Sendable, Equatable {
    /// The running code's dynamic status (`kSecCodeInfoStatus`).
    public var status: UInt32?
    /// The signature's flags (`kSecCodeInfoFlags`).
    public var flags: UInt32?
    /// The entitlements whose value is true; empty when the code has none.
    public var entitlements: Set<String>?
    /// `CFBundleVersion` from the signed Info.plist.
    public var build: String?

    public init(status: UInt32?, flags: UInt32?, entitlements: Set<String>?, build: String?) {
        self.status = status
        self.flags = flags
        self.entitlements = entitlements
        self.build = build
    }
}

/// The rules the signing facts must meet, apart from the requirement.
public struct PeerSigningPolicy: Sendable, Equatable {
    /// `kSecCodeStatusValid`, `kSecCodeStatusDebugged`, `kSecCodeSignatureRuntime`.
    static let statusValid: UInt32 = 0x1
    static let statusDebugged: UInt32 = 0x1000_0000
    static let flagRuntime: UInt32 = 0x1_0000
    /// Entitlements that let a debugger, other libraries, or loader variables into a process.
    public static let openEntitlements = ["com.apple.security.get-task-allow", "com.apple.security.cs.disable-library-validation",
                                          "com.apple.security.cs.allow-dyld-environment-variables"]

    /// The oldest build accepted: the service's own, dot-separated numbers.
    public let minimumBuild: [Int]

    /// Nil unless `minimumBuild` is dot-separated numbers.
    public init?(minimumBuild: String) {
        guard let parts = Self.build(minimumBuild) else { return nil }
        self.minimumBuild = parts
    }

    /// Nil when the facts meet every rule.
    public func refusal(_ facts: PeerSigningFacts) -> PeerRefusal? {
        guard let status = facts.status, let flags = facts.flags, let entitlements = facts.entitlements, let text = facts.build
        else { return .signingUnreadable(0) }
        guard flags & Self.flagRuntime != 0 else { return .noHardenedRuntime }
        guard status & Self.statusValid != 0, status & Self.statusDebugged == 0 else { return .debugged }
        if let open = Self.openEntitlements.first(where: entitlements.contains) { return .openEntitlement(open) }
        guard let build = Self.build(text) else { return .signingUnreadable(0) }
        guard !Self.isOlder(build, than: minimumBuild) else { return .buildTooOld }
        return nil
    }

    /// Dot-separated decimal numbers, as numbers; nil for anything else.
    static func build(_ text: String) -> [Int]? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count) else { return nil }
        var out: [Int] = []
        for part in parts {
            guard (1...9).contains(part.utf8.count), part.utf8.allSatisfy({ (48...57).contains($0) }), let value = Int(part) else { return nil }
            out.append(value)
        }
        return out
    }

    static func isOlder(_ build: [Int], than minimum: [Int]) -> Bool {
        for index in 0..<max(build.count, minimum.count) {
            let left = index < build.count ? build[index] : 0
            let right = index < minimum.count ? minimum[index] : 0
            if left != right { return left < right }
        }
        return false
    }
}

/// Checks the process at the other end of a connected socket.
public protocol SpeechPeerVerifier: AnyObject {
    func verify(descriptor: Int32) -> PeerVerdict
}

/// The app's designated requirement: Developer ID code of the app's bundle id, signed by its
/// team.
public struct AppCodeRequirement: Sendable, Equatable {
    public let team: String
    public let bundleId: String

    /// Nil unless `team` is ten upper-case letters or digits and `bundleId` is letters,
    /// digits, dots, and hyphens, so the text below cannot be changed by either.
    public init?(team: String, bundleId: String) {
        guard team.utf8.count == 10, team.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) }),
              (1...155).contains(bundleId.utf8.count),
              bundleId.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 46 || $0 == 45 }),
              !bundleId.hasPrefix("."), !bundleId.hasSuffix("."), !bundleId.contains("..")
        else { return nil }
        self.team = team
        self.bundleId = bundleId
    }

    /// The requirement in the system's language: the form Apple gives Developer ID code.
    public var text: String {
        "identifier \"\(bundleId)\" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"\(team)\""
    }
}

/// Refuses every peer.
public final class RefuseEveryPeer: SpeechPeerVerifier {
    public init() {}
    public func verify(descriptor: Int32) -> PeerVerdict { .refused(.unsupported) }
}

public enum SpeechPeerVerifiers {
    /// The check this platform offers: the code-signature check on the Mac, refusal elsewhere.
    public static func platform(_ requirement: AppCodeRequirement, policy: PeerSigningPolicy) -> SpeechPeerVerifier {
        #if os(macOS)
        return CodeSignaturePeerVerifier(requirement, policy: policy)
        #else
        return RefuseEveryPeer()
        #endif
    }

    /// The process id at the other end of a connected local socket, as the kernel recorded it
    /// at connect; nil when it cannot be read.
    public static func peerProcessId(_ descriptor: Int32) -> pid_t? {
        #if canImport(Darwin)
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0, length == socklen_t(MemoryLayout<pid_t>.size), pid > 0
        else { return nil }
        return pid
        #else
        // `struct ucred` is pid, uid, gid; it is declared only for GNU sources, so its layout
        // is spelled here.
        var credentials: (pid: Int32, uid: UInt32, gid: UInt32) = (0, 0, 0)
        var length = socklen_t(MemoryLayout<(Int32, UInt32, UInt32)>.size)
        guard getsockopt(descriptor, SOL_SOCKET, SO_PEERCRED, &credentials, &length) == 0,
              length == socklen_t(MemoryLayout<(Int32, UInt32, UInt32)>.size), credentials.pid > 0
        else { return nil }
        return credentials.pid
        #endif
    }
}

/// The app's check of the service before it sends `hello`: the socket's peer must be the
/// child the app started, and must pass `verifier` (the same requirement and rules the
/// service applies to the app). A same-user process can hold the lock or put its own socket
/// at the path; this keeps the app from telling it the capability or believing its state.
public struct SpeechServicePeerCheck {
    let child: pid_t
    let verifier: SpeechPeerVerifier
    let processId: (Int32) -> pid_t?

    public init(child: pid_t, verifier: SpeechPeerVerifier) {
        self.init(child: child, verifier: verifier, processId: SpeechPeerVerifiers.peerProcessId)
    }

    /// Any process id reader, for tests.
    init(child: pid_t, verifier: SpeechPeerVerifier, processId: @escaping (Int32) -> pid_t?) {
        self.child = child
        self.verifier = verifier
        self.processId = processId
    }

    public func verify(descriptor: Int32) -> PeerVerdict {
        guard let pid = processId(descriptor) else { return .refused(.noCredentials(errno)) }
        guard pid == child else { return .refused(.notTheChild) }
        return verifier.verify(descriptor: descriptor)
    }
}

#if os(macOS)
/// The Mac's check: the peer's audit token against a code requirement.
public final class CodeSignaturePeerVerifier: SpeechPeerVerifier {
    let requirementText: String
    let policy: PeerSigningPolicy

    public convenience init(_ requirement: AppCodeRequirement, policy: PeerSigningPolicy) {
        self.init(requirementText: requirement.text, policy: policy)
    }

    /// Any requirement, for tests.
    init(requirementText: String, policy: PeerSigningPolicy) {
        self.requirementText = requirementText
        self.policy = policy
    }

    public func verify(descriptor: Int32) -> PeerVerdict {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(descriptor, &uid, &gid) == 0 else { return .refused(.noCredentials(errno)) }
        guard uid == geteuid() else { return .refused(.otherUser) }
        guard let token = Self.auditToken(descriptor) else { return .refused(.noCredentials(errno)) }
        var requirement: SecRequirement?
        let compiled = SecRequirementCreateWithString(requirementText as CFString, SecCSFlags(), &requirement)
        guard compiled == errSecSuccess, let requirement else { return .refused(.requirementInvalid(compiled)) }
        let attributes = [kSecGuestAttributeAudit: token] as CFDictionary
        var code: SecCode?
        let found = SecCodeCopyGuestWithAttributes(nil, attributes, SecCSFlags(), &code)
        guard found == errSecSuccess, let code else { return .refused(.noCode(found)) }
        let checked = SecCodeCheckValidity(code, SecCSFlags(), requirement)
        guard checked == errSecSuccess else { return .refused(.notTheApp(checked)) }
        var facts = PeerSigningFacts(status: nil, flags: nil, entitlements: nil, build: nil)
        let read = Self.signingFacts(code, into: &facts)
        guard read == errSecSuccess else { return .refused(.signingUnreadable(read)) }
        if let refusal = policy.refusal(facts) { return .refused(refusal) }
        return .app
    }

    /// The running code's status, flags, true entitlements, and build.
    static func signingFacts(_ code: SecCode, into facts: inout PeerSigningFacts) -> OSStatus {
        var information: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSDynamicInformation | kSecCSSigningInformation | kSecCSRequirementInformation)
        let status = SecCodeCopySigningInformation(unsafeBitCast(code, to: SecStaticCode.self), flags, &information)
        guard status == errSecSuccess, let info = information as? [String: Any] else { return status == errSecSuccess ? errSecParam : status }
        facts.status = (info[kSecCodeInfoStatus as String] as? NSNumber)?.uint32Value
        facts.flags = (info[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value
        if let entitlements = info[kSecCodeInfoEntitlementsDict as String] {
            facts.entitlements = (entitlements as? [String: Any]).map { Set($0.compactMap { ($0.value as? Bool) == true ? $0.key : nil }) }
        } else {
            facts.entitlements = []
        }
        facts.build = (info[kSecCodeInfoPList as String] as? [String: Any])?["CFBundleVersion"] as? String
        return errSecSuccess
    }

    /// The peer's audit token, as the bytes the system takes.
    static func auditToken(_ descriptor: Int32) -> Data? {
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout<audit_token_t>.size)
        let status = withUnsafeMutablePointer(to: &token) { getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERTOKEN, $0, &length) }
        guard status == 0, length == socklen_t(MemoryLayout<audit_token_t>.size) else { return nil }
        return withUnsafeBytes(of: &token) { Data($0) }
    }

    /// This process's own designated requirement, for tests that need a peer that passes.
    static func ownDesignatedRequirement() -> String? {
        var me: SecCode?
        guard SecCodeCopySelf(SecCSFlags(), &me) == errSecSuccess, let me else { return nil }
        var requirement: SecRequirement?
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(me, SecCSFlags(), &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopyDesignatedRequirement(staticCode, SecCSFlags(), &requirement) == errSecSuccess, let requirement
        else { return nil }
        var text: CFString?
        guard SecRequirementCopyString(requirement, SecCSFlags(), &text) == errSecSuccess, let text else { return nil }
        return text as String
    }
}
#endif
