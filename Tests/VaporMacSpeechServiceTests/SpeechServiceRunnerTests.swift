import Foundation
import XCTest
@testable import VaporMacCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The service on real sockets in a temporary folder, with stub peers on socket pairs and a
/// real chunked capture fed by a stub audio source. Nothing opens a microphone.
final class SpeechServiceRunnerTests: XCTestCase {
    private var folder: TemporaryFolder!
    private var clock: StubServiceClock!
    private var capability: SpeechServiceCapability!

    override func setUpWithError() throws {
        folder = try TemporaryFolder(self)
        clock = StubServiceClock()
        var generator = SeededGenerator(state: 21)
        capability = SpeechServiceCapability.mint(using: &generator)
    }

    private var paths: SpeechServicePaths { SpeechServicePaths(stateFolder: folder.sub("state"))! }

    private func runner(_ recorder: SpeechServiceRecorder, verifier: SpeechPeerVerifier = StubVerifier()) throws -> SpeechServiceRunner {
        try SpeechServiceRunner(.onForTesting, configuration: SpeechServiceConfiguration(paths: paths), capability: capability,
                                verifier: verifier, recorder: recorder, clock: clock)
    }

    /// A peer that has said `hello` and read its welcome.
    private func app(_ runner: SpeechServiceRunner) throws -> StubPeer {
        try appWithSecret(runner).peer
    }

    /// The app after its `hello`, and the session secret of its `welcome`.
    private func appWithSecret(_ runner: SpeechServiceRunner) throws -> (peer: StubPeer, secret: String) {
        let (peer, end) = try StubPeer.pair()
        XCTAssertNotNil(runner.adopt(descriptor: end))
        peer.send(.hello(version: 1, capability: capability.wireText))
        runner.step(timeoutMs: 0)
        guard case .welcome(1, let secret, nil)? = peer.replies().first else {
            XCTFail("no welcome")
            return (peer, "")
        }
        return (peer, secret)
    }

    // MARK: The socket and its folder

    func testTheFolderAndSocketArePrivateBeforeUse() throws {
        let service = try runner(StubRecorder())
        XCTAssertEqual(folder.mode("state"), 0o700)
        XCTAssertEqual(folder.mode("state/speech.sock"), 0o600)
        XCTAssertEqual(folder.mode("state/speech.sock.lock"), 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: paths.stateFolder).sorted(), ["speech.sock", "speech.sock.lock"],
                       "no temporary name is left")
        XCTAssertEqual(service.socketNames, ["speech.sock"], "the service serves one socket")
    }

    /// A folder this user owns but left open is narrowed before the socket is made; a link
    /// in its place is refused.
    func testAnOpenFolderIsNarrowedAndALinkIsRefused() throws {
        XCTAssertEqual(mkdir(paths.stateFolder, 0o755), 0)
        XCTAssertEqual(chmod(paths.stateFolder, 0o777), 0)
        _ = try runner(StubRecorder())
        XCTAssertEqual(folder.mode("state"), 0o700)

        let elsewhere = folder.sub("elsewhere")
        XCTAssertEqual(mkdir(elsewhere, 0o700), 0)
        XCTAssertEqual(symlink(elsewhere, folder.sub("linked")), 0)
        let linked = try XCTUnwrap(SpeechServicePaths(stateFolder: folder.sub("linked")))
        XCTAssertThrowsError(try SpeechSocketListener.open(.onForTesting, paths: linked)) {
            XCTAssertEqual($0 as? SpeechServiceError, .folderNotPrivate)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: elsewhere), [])
    }

    func testASecondServiceIsRefused() throws {
        let first = try runner(StubRecorder())
        XCTAssertThrowsError(try runner(StubRecorder())) { XCTAssertEqual($0 as? SpeechServiceError, .inUse) }
        _ = first
    }

    func testAStaleSocketIsReplacedAndTheSocketGoesAtExit() throws {
        var staleInode: UInt64?
        do {
            let stale = try runner(StubRecorder())
            staleInode = inode(paths.socketPath)
            withExtendedLifetime(stale) {}
        }
        // Dropping the runner without an exit removes its socket too.
        XCTAssertNil(inode(paths.socketPath))
        XCTAssertEqual(symlink("/nonexistent", paths.socketPath), 0, "something left at the socket's name")
        let service = try runner(StubRecorder())
        XCTAssertNotEqual(inode(paths.socketPath), staleInode)
        XCTAssertEqual(folder.mode("state/speech.sock"), 0o600)
        clock.advance(SpeechServiceCapability.presentationMs)
        XCTAssertEqual(service.step(timeoutMs: 0), .noApp)
        XCTAssertNil(inode(paths.socketPath), "the socket is removed at exit")
    }

    func testAPathTooLongIsRefused() throws {
        let deep = try XCTUnwrap(SpeechServicePaths(stateFolder: folder.sub(String(repeating: "d", count: 100))))
        XCTAssertThrowsError(try SpeechSocketListener.open(.onForTesting, paths: deep)) {
            XCTAssertEqual($0 as? SpeechServiceError, .pathTooLong)
        }
    }

    private func inode(_ path: String) -> UInt64? {
        var info = stat()
        return lstat(path, &info) == 0 ? UInt64(info.st_ino) : nil
    }

    // MARK: Peers

    /// A peer that connects through `speech.sock` and fails the check reads nothing and finds
    /// the connection closed.
    func testAPeerThroughTheSocketThatFailsTheCheckGetsNothing() throws {
        let verifier = StubVerifier(.refused(.notTheApp(-67050)))
        let service = try runner(StubRecorder(), verifier: verifier)
        #if canImport(Darwin)
        let client = socket(AF_UNIX, SOCK_STREAM, 0)
        #else
        let client = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        var address = try SocketAddress(path: paths.socketPath)
        XCTAssertEqual(address.withPointer { connect(client, $0, $1) }, 0)
        XCTAssertTrue(prepareConnection(client))
        let peer = StubPeer(descriptor: client)
        peer.send(.hello(version: 1, capability: capability.wireText))
        service.step(timeoutMs: 0)
        XCTAssertEqual(verifier.checks, 1)
        XCTAssertEqual(peer.replies(), [])
        XCTAssertTrue(peer.closed)
        XCTAssertEqual(peer.bytesReceived, 0)
        XCTAssertFalse(service.core.capabilityConsumed)
    }

    func testAPeerOnASocketPairThatFailsTheCheckGetsNothing() throws {
        let service = try runner(StubRecorder(), verifier: StubVerifier(.refused(.noCode(-67065))))
        let (peer, end) = try StubPeer.pair()
        XCTAssertNil(service.adopt(descriptor: end))
        peer.send(.hello(version: 1, capability: capability.wireText))
        service.step(timeoutMs: 0)
        XCTAssertEqual(peer.replies(), [])
        XCTAssertTrue(peer.closed)
        XCTAssertEqual(peer.bytesReceived, 0)
    }

    func testALineTooLongClosesTheConnection() throws {
        let service = try runner(StubRecorder())
        let peer = try app(service)
        // More than a socket buffer holds: sent in turns with the service reading.
        var unsent = [UInt8](repeating: 0x20, count: SpeechWire.maxLineBytes + 10)[...]
        for _ in 0..<100 where !unsent.isEmpty {
            guard let sent = sendSome(peer.descriptor, unsent) else { break }
            unsent = unsent.dropFirst(sent)
            service.step(timeoutMs: 0)
        }
        service.step(timeoutMs: 0)
        _ = peer.replies()
        XCTAssertTrue(peer.closed)
        XCTAssertEqual(service.core.phase, .orphaned(paused: false))
    }

    // MARK: A recording through the service

    func testARecordingOverASocketPair() throws {
        let rig = try CaptureRig(root: folder.sub("recordings"), clock: clock)
        XCTAssertEqual(mkdir(folder.sub("recordings"), 0o700), 0)
        let service = try runner(rig.recorder)
        let peer = try app(service)
        let id = "rec_01JSERVICE"
        peer.send(.start(request: 1, recording: id, mode: .prompt))
        service.step(timeoutMs: 0)
        guard case .state(1, let started?)? = peer.replies().first else { return XCTFail("no state") }
        XCTAssertEqual(started.phase, .listening)
        XCTAssertTrue(rig.source.isOpen)
        XCTAssertTrue(rig.power.held)

        rig.source.feed(seconds: 3)
        service.step(timeoutMs: 0)
        peer.send(.pause(request: 2, reason: .toggle))
        service.step(timeoutMs: 0)
        guard case .state(2, let paused?)? = peer.replies().last else { return XCTFail("no state") }
        XCTAssertEqual(paused.phase, .paused)
        XCTAssertEqual(paused.speechMs, 3_000)
        XCTAssertFalse(rig.source.isOpen)
        XCTAssertFalse(rig.power.held)

        peer.send(.finish(request: 3))
        service.step(timeoutMs: 0)
        guard case .state(3, let finished?)? = peer.replies().last else { return XCTFail("no state") }
        XCTAssertEqual(finished.phase, .processing)
        let manifest = try rig.manifest(id)
        XCTAssertEqual(manifest.recording.phase, .processing)
        XCTAssertEqual(manifest.recording.speechSamples, 48_000)
        XCTAssertEqual(folder.mode("recordings/\(id)"), 0o700)
    }

    /// The app process dies mid-recording: its connection ends. The service pauses the
    /// recording 10 s later, writing the pause to the manifest, and exits 60 s after that;
    /// the recording stays on disk, paused, for the next launch to offer.
    func testAnAppKilledMidRecordingLeavesARecordingPausedAndTheServiceExits() throws {
        XCTAssertEqual(mkdir(folder.sub("recordings"), 0o700), 0)
        let rig = try CaptureRig(root: folder.sub("recordings"), clock: clock)
        let service = try runner(rig.recorder)
        var peer: StubPeer? = try app(service)
        let id = "rec_01JORPHAN"
        peer!.send(.start(request: 1, recording: id, mode: .meeting))
        service.step(timeoutMs: 0)
        rig.source.feed(seconds: 2)
        service.step(timeoutMs: 0)
        peer = nil
        service.step(timeoutMs: 0)
        XCTAssertEqual(service.core.phase, .orphaned(paused: false))
        rig.source.feed(seconds: 5)
        clock.advance(9_000)
        service.step(timeoutMs: 0)
        XCTAssertTrue(rig.source.isOpen, "still listening at 9 s")
        clock.advance(1_000)
        service.step(timeoutMs: 0)
        XCTAssertFalse(rig.source.isOpen, "paused at 10 s")
        XCTAssertFalse(rig.power.held)
        var manifest = try rig.manifest(id)
        XCTAssertEqual(manifest.recording.phase, .paused)
        XCTAssertEqual(manifest.recording.pauseReason, .appClosed)
        XCTAssertEqual(manifest.recording.speechSamples, 7 * 16_000, "every sample delivered before the pause is kept")
        clock.advance(SpeechServiceCore.orphanExitMs)
        XCTAssertEqual(service.step(timeoutMs: 0), .orphaned)
        manifest = try rig.manifest(id)
        XCTAssertEqual(manifest.recording.phase, .paused)
        XCTAssertNil(inode(paths.socketPath))
    }

    /// The app's connection drops while the service records. A relaunched app, which holds
    /// no secret, is refused and the recording is untouched; the same app instance, on a new
    /// connection with its secret, attaches and finds the recording listening.
    func testOnlyTheAppWithItsSecretReattachesToItsRecording() throws {
        XCTAssertEqual(mkdir(folder.sub("recordings"), 0o700), 0)
        let rig = try CaptureRig(root: folder.sub("recordings"), clock: clock)
        let service = try runner(rig.recorder)
        var first: StubPeer?
        let secret: String
        do {
            let started = try appWithSecret(service)
            first = started.peer
            secret = started.secret
        }
        first!.send(.start(request: 1, recording: "rec_01JRESTART", mode: .prompt))
        service.step(timeoutMs: 0)
        first = nil
        service.step(timeoutMs: 0)
        clock.advance(4_000)
        rig.source.feed(seconds: 1)
        service.step(timeoutMs: 0)

        let (relaunched, relaunchedEnd) = try StubPeer.pair()
        service.adopt(descriptor: relaunchedEnd)
        relaunched.send(.attach(version: 1, session: nil))
        relaunched.send(.status(request: 1))
        service.step(timeoutMs: 0)
        XCTAssertEqual(relaunched.replies(), [.refused(request: nil, code: .noSecret)])
        XCTAssertTrue(relaunched.closed)
        XCTAssertEqual(service.core.phase, .orphaned(paused: false))

        let (second, end) = try StubPeer.pair()
        service.adopt(descriptor: end)
        second.send(.attach(version: 1, session: secret))
        service.step(timeoutMs: 0)
        guard case .welcome(1, _, let status?)? = second.replies().first else { return XCTFail("no welcome") }
        XCTAssertEqual(status.id, "rec_01JRESTART")
        XCTAssertEqual(status.phase, .listening)
        XCTAssertEqual(service.core.phase, .attached)
        clock.advance(SpeechServiceCore.orphanPauseMs)
        service.step(timeoutMs: 0)
        XCTAssertTrue(rig.source.isOpen)
    }

    // MARK: Many peers at once

    /// A connection made without blocking, which may fail when the backlog is full.
    private func knock() -> Int32? {
        #if canImport(Darwin)
        let client = socket(AF_UNIX, SOCK_STREAM, 0)
        #else
        let client = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard client >= 0, fcntl(client, F_SETFL, O_NONBLOCK) == 0, var address = try? SocketAddress(path: paths.socketPath) else { return nil }
        guard address.withPointer({ connect(client, $0, $1) }) == 0 else {
            _ = closeDescriptor(client)
            return nil
        }
        return client
    }

    /// One step takes at most 16 peers from the backlog, and a peer that arrives while the
    /// rules hold their most connections is closed before the check runs.
    func testAStepChecksOnlyWhatItCanHold() throws {
        let verifier = StubVerifier()
        let service = try runner(StubRecorder(), verifier: verifier)
        var clients: [Int32] = []
        defer { for client in clients { _ = closeDescriptor(client) } }
        for _ in 0..<8 { if let client = knock() { clients.append(client) } }
        XCTAssertGreaterThanOrEqual(clients.count, 5)
        service.step(timeoutMs: 0)
        XCTAssertEqual(verifier.checks, SpeechServiceCore.maxConnections, "only the peers that fit were checked")
        XCTAssertEqual(service.core.connectionCount, SpeechServiceCore.maxConnections)
        XCTAssertLessThanOrEqual(service.core.refusedPeers, SpeechServiceRunner.maxAcceptsPerStep)
    }

    /// When refusals fill a window, the backlog is left for the rest of the window.
    func testAFloodOfRefusedPeersIsLeftInTheBacklogUntilTheWindowEnds() throws {
        let verifier = StubVerifier(.refused(.notTheApp(-67050)))
        let service = try runner(StubRecorder(), verifier: verifier)
        var clients: [Int32] = []
        defer { for client in clients { _ = closeDescriptor(client) } }
        for _ in 0..<20 {
            for _ in 0..<8 { if let client = knock() { clients.append(client) } }
            service.step(timeoutMs: 0)
        }
        XCTAssertEqual(service.core.refusedPeers, SpeechServiceRunner.maxRefusalsPerWindow)
        XCTAssertEqual(verifier.checks, SpeechServiceRunner.maxRefusalsPerWindow)
        clock.advance(SpeechServiceRunner.refusalWindowMs)
        service.step(timeoutMs: 0)
        XCTAssertGreaterThan(verifier.checks, SpeechServiceRunner.maxRefusalsPerWindow, "a new window takes the backlog again")
    }

    /// The app's connection to the service is close-on-exec from the start.
    func testTheAppsConnectionIsCloseOnExec() throws {
        let service = try runner(StubRecorder())
        let client = try SpeechSocketClient.connect(paths)
        defer { _ = closeDescriptor(client) }
        XCTAssertNotEqual(fcntl(client, F_GETFD) & FD_CLOEXEC, 0)
        service.step(timeoutMs: 0)
        XCTAssertEqual(service.core.connectionCount, 1)
        XCTAssertThrowsError(try SpeechSocketClient.connect(XCTUnwrap(SpeechServicePaths(stateFolder: folder.sub("none")))))
    }
}
