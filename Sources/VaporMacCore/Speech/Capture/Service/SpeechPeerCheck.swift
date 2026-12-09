import Foundation
#if canImport(Darwin)
import Darwin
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
// that does not compile, or a signature that does not satisfy it. Where there is no such
// check (Linux), every peer is refused.
//
// This proves which program is at the other end. It does not prove that the person, rather
// than a program driving the app's interface, asked for what the app sends.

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
    public static func platform(_ requirement: AppCodeRequirement) -> SpeechPeerVerifier {
        #if os(macOS)
        return CodeSignaturePeerVerifier(requirement)
        #else
        return RefuseEveryPeer()
        #endif
    }
}

#if os(macOS)
/// The Mac's check: the peer's audit token against a code requirement.
public final class CodeSignaturePeerVerifier: SpeechPeerVerifier {
    let requirementText: String

    public convenience init(_ requirement: AppCodeRequirement) {
        self.init(requirementText: requirement.text)
    }

    /// Any requirement, for tests.
    init(requirementText: String) {
        self.requirementText = requirementText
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
        return .app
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
