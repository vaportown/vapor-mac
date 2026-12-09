import Foundation
import XCTest
@testable import VaporMacCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if os(macOS)
import Security
#endif

/// The code-signature check on the speech socket's peers. The real check runs on the Mac
/// against this test process, which is not the app: it must refuse, and every error on the
/// way must refuse. A peer that passes is shown with this process's own designated
/// requirement. The Developer ID signature of the app itself cannot be produced here; the
/// stub verifier stands in for it in the service's tests.
final class SpeechPeerCheckTests: XCTestCase {
    func testTheRequirementIsTheAppsTeamAndBundle() throws {
        let requirement = try XCTUnwrap(AppCodeRequirement(team: "8AAP53VTW3", bundleId: "town.vapor.mac"))
        XCTAssertEqual(requirement.text,
                       #"identifier "town.vapor.mac" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists"#
                           + #" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "8AAP53VTW3""#)
    }

    /// Neither part can change the requirement's text.
    func testOnlyPlainNamesMakeARequirement() {
        for (team, bundle) in [
            ("8AAP53VTW", "town.vapor.mac"), ("8AAP53VTW3X", "town.vapor.mac"), ("8aap53vtw3", "town.vapor.mac"),
            ("8AAP53VTW3", "town.vapor.mac\" or anchor apple"), ("8AAP53VTW3", ""), ("8AAP53VTW3", ".town"),
            ("8AAP53VTW3", "town..vapor"), ("8AAP53VTW3", "town vapor"), ("8AAP53VTW\"", "town.vapor.mac"),
        ] {
            XCTAssertNil(AppCodeRequirement(team: team, bundleId: bundle), "\(team) \(bundle)")
        }
    }

    func testRefuseEveryPeerRefuses() throws {
        let (peer, service) = try StubPeer.pair()
        defer { _ = closeDescriptor(service) }
        XCTAssertEqual(RefuseEveryPeer().verify(descriptor: service), .refused(.unsupported))
        _ = peer
    }

    /// The platform's check refuses this test process: on the Mac because it is not the app,
    /// elsewhere because there is no check.
    func testThePlatformCheckRefusesThisProcess() throws {
        let requirement = try XCTUnwrap(AppCodeRequirement(team: "8AAP53VTW3", bundleId: "town.vapor.mac"))
        let (peer, service) = try StubPeer.pair()
        defer { _ = closeDescriptor(service) }
        let verdict = SpeechPeerVerifiers.platform(requirement, policy: Self.policy).verify(descriptor: service)
        #if os(macOS)
        guard case .refused(.notTheApp) = verdict else { return XCTFail("\(verdict)") }
        #else
        XCTAssertEqual(verdict, .refused(.unsupported))
        #endif
        _ = peer
    }

    #if os(macOS)
    /// Every failure on the way to the verdict refuses: no socket, a closed descriptor, a
    /// requirement that does not compile.
    func testEveryErrorRefuses() throws {
        let requirement = try XCTUnwrap(AppCodeRequirement(team: "8AAP53VTW3", bundleId: "town.vapor.mac"))
        let verifier = CodeSignaturePeerVerifier(requirement, policy: Self.policy)
        var ends: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&ends), 0)
        guard case .refused(.noCredentials) = verifier.verify(descriptor: ends[0]) else { return XCTFail("a pipe has no peer") }
        _ = closeDescriptor(ends[0])
        _ = closeDescriptor(ends[1])
        guard case .refused(.noCredentials) = verifier.verify(descriptor: ends[0]) else { return XCTFail("a closed descriptor") }

        let (peer, service) = try StubPeer.pair()
        defer { _ = closeDescriptor(service) }
        guard case .refused(.requirementInvalid) = CodeSignaturePeerVerifier(requirementText: "this is not a requirement", policy: Self.policy).verify(descriptor: service)
        else { return XCTFail("a requirement that does not compile") }
        _ = peer
    }

    /// A peer that satisfies the requirement (here, this process's own designated
    /// requirement) reaches the signing rules, which read its facts from the running code.
    /// The test runner is not a hardened, release build, so the rules decide; with rules it
    /// meets, it passes.
    func testAPeerThatSatisfiesTheRequirementReachesTheSigningRules() throws {
        guard let own = CodeSignaturePeerVerifier.ownDesignatedRequirement() else {
            throw XCTSkip("this test process has no designated requirement")
        }
        let (peer, service) = try StubPeer.pair()
        defer { _ = closeDescriptor(service) }
        let verdict = CodeSignaturePeerVerifier(requirementText: own, policy: Self.policy).verify(descriptor: service)
        switch verdict {
        case .app, .refused(.noHardenedRuntime), .refused(.debugged), .refused(.openEntitlement), .refused(.buildTooOld), .refused(.signingUnreadable): break
        default: XCTFail("\(verdict)")
        }
        XCTAssertNotNil(CodeSignaturePeerVerifier.auditToken(service))
        var me: SecCode?
        XCTAssertEqual(SecCodeCopySelf(SecCSFlags(), &me), errSecSuccess)
        var facts = PeerSigningFacts(status: nil, flags: nil, entitlements: nil, build: nil)
        XCTAssertEqual(CodeSignaturePeerVerifier.signingFacts(try XCTUnwrap(me), into: &facts), errSecSuccess)
        XCTAssertNotNil(facts.status, "the dynamic status is read")
        XCTAssertNotNil(facts.flags)
        XCTAssertNotNil(facts.entitlements)
        _ = peer
    }

    /// The check reads a connection accepted on the service's socket as well as a socket
    /// pair, and still refuses this process for the app's requirement after the client end
    /// has closed.
    func testTheCheckRefusesAnAcceptedConnection() throws {
        let folder = try TemporaryFolder(self)
        let paths = try XCTUnwrap(SpeechServicePaths(stateFolder: folder.sub("state")))
        let listener = try SpeechSocketListener.open(.onForTesting, paths: paths)
        defer { listener.close() }
        let client = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = try SocketAddress(path: paths.socketPath)
        XCTAssertEqual(address.withPointer { connect(client, $0, $1) }, 0)
        let accepted = try XCTUnwrap(listener.accept())
        defer { _ = closeDescriptor(accepted) }
        _ = closeDescriptor(client)
        let requirement = try XCTUnwrap(AppCodeRequirement(team: "8AAP53VTW3", bundleId: "town.vapor.mac"))
        guard case .refused = CodeSignaturePeerVerifier(requirement, policy: Self.policy).verify(descriptor: accepted) else { return XCTFail("not refused") }
    }
    #endif

    // MARK: The signing rules

    static let policy = PeerSigningPolicy(minimumBuild: "45")!
    static let good = PeerSigningFacts(status: 0x1 | 0x1_0000, flags: 0x1_0000, entitlements: ["com.apple.security.device.audio-input"], build: "45")

    func testTheSigningRules() {
        XCTAssertNil(Self.policy.refusal(Self.good))
        var facts = Self.good
        facts.build = "46"
        XCTAssertNil(Self.policy.refusal(facts))
        let cases: [(PeerSigningFacts, PeerRefusal)] = [
            (PeerSigningFacts(status: nil, flags: 0x1_0000, entitlements: [], build: "45"), .signingUnreadable(0)),
            (PeerSigningFacts(status: 0x1, flags: nil, entitlements: [], build: "45"), .signingUnreadable(0)),
            (PeerSigningFacts(status: 0x1, flags: 0x1_0000, entitlements: nil, build: "45"), .signingUnreadable(0)),
            (PeerSigningFacts(status: 0x1, flags: 0x1_0000, entitlements: [], build: nil), .signingUnreadable(0)),
            (PeerSigningFacts(status: 0x1, flags: 0x1_0000, entitlements: [], build: "45a"), .signingUnreadable(0)),
            (PeerSigningFacts(status: 0x1, flags: 0, entitlements: [], build: "45"), .noHardenedRuntime),
            (PeerSigningFacts(status: 0x1 | 0x1000_0000, flags: 0x1_0000, entitlements: [], build: "45"), .debugged),
            (PeerSigningFacts(status: 0, flags: 0x1_0000, entitlements: [], build: "45"), .debugged),
            (PeerSigningFacts(status: 0x1, flags: 0x1_0000, entitlements: ["com.apple.security.get-task-allow"], build: "45"),
             .openEntitlement("com.apple.security.get-task-allow")),
            (PeerSigningFacts(status: 0x1, flags: 0x1_0000, entitlements: ["com.apple.security.cs.disable-library-validation"], build: "45"),
             .openEntitlement("com.apple.security.cs.disable-library-validation")),
            (PeerSigningFacts(status: 0x1, flags: 0x1_0000, entitlements: ["com.apple.security.cs.allow-dyld-environment-variables"], build: "45"),
             .openEntitlement("com.apple.security.cs.allow-dyld-environment-variables")),
            (PeerSigningFacts(status: 0x1, flags: 0x1_0000, entitlements: [], build: "44"), .buildTooOld),
            (PeerSigningFacts(status: 0x1, flags: 0x1_0000, entitlements: [], build: "9"), .buildTooOld),
        ]
        for (facts, refusal) in cases { XCTAssertEqual(Self.policy.refusal(facts), refusal, "\(facts)") }
    }

    /// Builds compare as numbers, part by part, never as text.
    func testBuildsCompareAsNumbers() {
        XCTAssertNil(PeerSigningPolicy(minimumBuild: ""))
        XCTAssertNil(PeerSigningPolicy(minimumBuild: "1..2"))
        XCTAssertNil(PeerSigningPolicy(minimumBuild: "-1"))
        let policy = PeerSigningPolicy(minimumBuild: "10.2")!
        for (build, older) in [("9.9", true), ("10", true), ("10.1", true), ("10.2", false), ("10.2.0", false), ("10.10", false), ("11", false)] {
            var facts = Self.good
            facts.build = build
            XCTAssertEqual(policy.refusal(facts) == .buildTooOld, older, build)
        }
    }

    // MARK: The app's check of the service

    func testTheAppChecksTheServiceIsItsChild() throws {
        let (peer, end) = try StubPeer.pair()
        defer { _ = closeDescriptor(end) }
        XCTAssertEqual(SpeechPeerVerifiers.peerProcessId(end), getpid(), "a socket pair's peer is this process")
        let verifier = StubVerifier()
        XCTAssertEqual(SpeechServicePeerCheck(child: getpid(), verifier: verifier).verify(descriptor: end), .app)
        XCTAssertEqual(SpeechServicePeerCheck(child: getpid() + 1, verifier: verifier).verify(descriptor: end), .refused(.notTheChild))
        XCTAssertEqual(verifier.checks, 1, "a peer that is not the child is not checked further")
        XCTAssertEqual(SpeechServicePeerCheck(child: getpid(), verifier: StubVerifier(.refused(.notTheApp(-67050)))).verify(descriptor: end),
                       .refused(.notTheApp(-67050)))
        guard case .refused(.noCredentials) = SpeechServicePeerCheck(child: getpid(), verifier: verifier, processId: { _ in nil }).verify(descriptor: end)
        else { return XCTFail("an unreadable peer") }
        _ = peer
    }
}
