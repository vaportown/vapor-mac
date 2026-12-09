import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if os(macOS)
import Security
#endif

// A second barrier on the speech socket: a check of the code at the other end of each
// connection, before anything is read from it or sent to it. On the Mac the check reads the
// peer's audit token from the socket (`LOCAL_PEERTOKEN`), asks the system for that process's
// code, and checks it against the app's designated requirement (team and bundle id). Then,
// from the running code's signing information, the peer must run with the hardened runtime,
// must not be under a debugger, and must hold none of the entitlements that let other code
// into it. Any error or unreadable field refuses. Where there is no such check (Linux), every
// peer is refused.
//
// What it does not prove: the token names a process associated with the socket when the
// check reads it, which is not necessarily the process that opened the connection or the one
// that sends its lines. It proves a binary, not an entry of it either: every entry of the
// same signed binary passes, `--dictate-prompt` started from a terminal and the renders
// included. So no rule rests on it alone: a connection acts only with a secret, the one-time
// capability in the first `hello` and the session secret in every `attach`
// (`SpeechServiceCore`). It does not prove that the person, rather than a program driving the
// app's interface, asked for what the app sends.
//
// It has no minimum build: the build number comes from the bundle's Info.plist, read apart
// from the check of the running code, so it could describe other code than the code checked.
//
// The app checks the service the same way before it sends `hello`
// (`SpeechServicePeerCheck`): from one audit token, the process id must be the child it
// started, which the app has not reaped, and the code must satisfy the same requirement.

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

    public init(status: UInt32?, flags: UInt32?, entitlements: Set<String>?) {
        self.status = status
        self.flags = flags
        self.entitlements = entitlements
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

    public init() {}

    /// Nil when the facts meet every rule.
    public func refusal(_ facts: PeerSigningFacts) -> PeerRefusal? {
        guard let status = facts.status, let flags = facts.flags, let entitlements = facts.entitlements else { return .signingUnreadable(0) }
        guard flags & Self.flagRuntime != 0 else { return .noHardenedRuntime }
        guard status & Self.statusValid != 0, status & Self.statusDebugged == 0 else { return .debugged }
        if let open = Self.openEntitlements.first(where: entitlements.contains) { return .openEntitlement(open) }
        return nil
    }
}

/// Checks the process at the other end of a connected socket.
public protocol SpeechPeerVerifier: AnyObject {
    func verify(descriptor: Int32) -> PeerVerdict
}

/// A peer's audit token, read once, and the process id taken from it.
public struct SpeechPeerToken: Sendable, Equatable {
    public let processId: pid_t
    let bytes: [UInt8]

    init(processId: pid_t, bytes: [UInt8]) {
        self.processId = processId
        self.bytes = bytes
    }
}

/// A check that can judge a token already read, so that one token gives both the process id
/// and the code.
public protocol SpeechPeerTokenVerifier: SpeechPeerVerifier {
    func token(_ descriptor: Int32) -> SpeechPeerToken?
    func verify(token: SpeechPeerToken) -> PeerVerdict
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
public final class RefuseEveryPeer: SpeechPeerTokenVerifier {
    public init() {}
    public func verify(descriptor: Int32) -> PeerVerdict { .refused(.unsupported) }
    public func token(_ descriptor: Int32) -> SpeechPeerToken? { nil }
    public func verify(token: SpeechPeerToken) -> PeerVerdict { .refused(.unsupported) }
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
}

/// The app's check of the service before it sends `hello`. From one audit token of the
/// socket's peer, the process id must be `child`, the service the app started, and the code
/// must pass `verifier` (the same requirement and rules the service applies to the app). The
/// app does not reap the child before this check is done, so its process id names no other
/// process. A same-user process can hold the lock or put its own socket at the path; this
/// keeps the app from telling it the capability or believing its state.
public struct SpeechServicePeerCheck {
    let child: pid_t
    let verifier: SpeechPeerTokenVerifier

    public init(child: pid_t, verifier: SpeechPeerTokenVerifier) {
        self.child = child
        self.verifier = verifier
    }

    public func verify(descriptor: Int32) -> PeerVerdict {
        guard let token = verifier.token(descriptor) else { return .refused(.noCredentials(errno)) }
        guard token.processId == child else { return .refused(.notTheChild) }
        return verifier.verify(token: token)
    }
}

#if os(macOS)
/// The Mac's check: the peer's audit token against a code requirement.
public final class CodeSignaturePeerVerifier: SpeechPeerTokenVerifier {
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
        guard let token = token(descriptor) else { return .refused(.noCredentials(errno)) }
        return verify(token: token)
    }

    public func token(_ descriptor: Int32) -> SpeechPeerToken? {
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout<audit_token_t>.size)
        let status = withUnsafeMutablePointer(to: &token) { getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERTOKEN, $0, &length) }
        guard status == 0, length == socklen_t(MemoryLayout<audit_token_t>.size) else { return nil }
        return SpeechPeerToken(processId: audit_token_to_pid(token), bytes: withUnsafeBytes(of: &token) { Array($0) })
    }

    public func verify(token peer: SpeechPeerToken) -> PeerVerdict {
        guard peer.bytes.count == MemoryLayout<audit_token_t>.size else { return .refused(.noCredentials(0)) }
        var audit = audit_token_t()
        withUnsafeMutableBytes(of: &audit) { $0.copyBytes(from: peer.bytes) }
        guard audit_token_to_euid(audit) == geteuid() else { return .refused(.otherUser) }
        let token = Data(peer.bytes)
        var requirement: SecRequirement?
        let compiled = SecRequirementCreateWithString(requirementText as CFString, SecCSFlags(), &requirement)
        guard compiled == errSecSuccess, let requirement else { return .refused(.requirementInvalid(compiled)) }
        let attributes = [kSecGuestAttributeAudit: token] as CFDictionary
        var code: SecCode?
        let found = SecCodeCopyGuestWithAttributes(nil, attributes, SecCSFlags(), &code)
        guard found == errSecSuccess, let code else { return .refused(.noCode(found)) }
        let checked = SecCodeCheckValidity(code, SecCSFlags(), requirement)
        guard checked == errSecSuccess else { return .refused(.notTheApp(checked)) }
        var facts = PeerSigningFacts(status: nil, flags: nil, entitlements: nil)
        let read = Self.signingFacts(code, into: &facts)
        guard read == errSecSuccess else { return .refused(.signingUnreadable(read)) }
        if let refusal = policy.refusal(facts) { return .refused(refusal) }
        return .app
    }

    /// The running code's status, flags, and true entitlements.
    static func signingFacts(_ code: SecCode, into facts: inout PeerSigningFacts) -> OSStatus {
        var information: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSDynamicInformation | kSecCSSigningInformation)
        let status = SecCodeCopySigningInformation(unsafeBitCast(code, to: SecStaticCode.self), flags, &information)
        guard status == errSecSuccess, let info = information as? [String: Any] else { return status == errSecSuccess ? errSecParam : status }
        facts.status = (info[kSecCodeInfoStatus as String] as? NSNumber)?.uint32Value
        facts.flags = (info[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value
        if let entitlements = info[kSecCodeInfoEntitlementsDict as String] {
            facts.entitlements = (entitlements as? [String: Any]).map { Set($0.compactMap { ($0.value as? Bool) == true ? $0.key : nil }) }
        } else {
            facts.entitlements = []
        }
        return errSecSuccess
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
