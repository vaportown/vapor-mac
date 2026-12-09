import Foundation
import XCTest
@testable import VaporMacCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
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
        let verdict = SpeechPeerVerifiers.platform(requirement).verify(descriptor: service)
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
        let verifier = CodeSignaturePeerVerifier(requirement)
        var ends: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&ends), 0)
        guard case .refused(.noCredentials) = verifier.verify(descriptor: ends[0]) else { return XCTFail("a pipe has no peer") }
        _ = closeDescriptor(ends[0])
        _ = closeDescriptor(ends[1])
        guard case .refused(.noCredentials) = verifier.verify(descriptor: ends[0]) else { return XCTFail("a closed descriptor") }

        let (peer, service) = try StubPeer.pair()
        defer { _ = closeDescriptor(service) }
        guard case .refused(.requirementInvalid) = CodeSignaturePeerVerifier(requirementText: "this is not a requirement").verify(descriptor: service)
        else { return XCTFail("a requirement that does not compile") }
        _ = peer
    }

    /// The same check passes a peer that satisfies the requirement: here, this process's own
    /// designated requirement, read from its own signature.
    func testAPeerThatSatisfiesTheRequirementPasses() throws {
        guard let own = CodeSignaturePeerVerifier.ownDesignatedRequirement() else {
            throw XCTSkip("this test process has no designated requirement")
        }
        let (peer, service) = try StubPeer.pair()
        defer { _ = closeDescriptor(service) }
        XCTAssertEqual(CodeSignaturePeerVerifier(requirementText: own).verify(descriptor: service), .app)
        XCTAssertNotNil(CodeSignaturePeerVerifier.auditToken(service))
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
        guard case .refused = CodeSignaturePeerVerifier(requirement).verify(descriptor: accepted) else { return XCTFail("not refused") }
    }
    #endif
}
