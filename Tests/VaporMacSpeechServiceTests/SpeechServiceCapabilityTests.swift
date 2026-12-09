import Foundation
import XCTest
@testable import VaporMacCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// How the app mints the capability and hands it over, and how the service takes it.
final class SpeechServiceCapabilityTests: XCTestCase {
    func testMintingIsThirtyTwoRandomBytes() {
        var a = SeededGenerator(state: 1), b = SeededGenerator(state: 1), c = SeededGenerator(state: 2)
        let first = SpeechServiceCapability.mint(using: &a)
        XCTAssertEqual(first.bytes.count, 32)
        XCTAssertTrue(first.matches(SpeechServiceCapability.mint(using: &b)), "the same source gives the same bytes")
        XCTAssertFalse(first.matches(SpeechServiceCapability.mint(using: &c)))
        XCTAssertFalse(SpeechServiceCapability.mint().matches(SpeechServiceCapability.mint()), "the system source differs each time")
        XCTAssertEqual(first.description, "SpeechServiceCapability(redacted)")
        XCTAssertFalse("\(first)".contains(first.wireText))
    }

    func testTheWireFormIsCanonicalBase64() throws {
        var generator = SeededGenerator(state: 9)
        let capability = SpeechServiceCapability.mint(using: &generator)
        XCTAssertEqual(capability.wireText.utf8.count, 44)
        XCTAssertTrue(try XCTUnwrap(SpeechServiceCapability(wireText: capability.wireText)).matches(capability))
        XCTAssertNil(SpeechServiceCapability(wireText: String(capability.wireText.dropLast(2)) + "=="), "a non-canonical spelling")
        XCTAssertNil(SpeechServiceCapability(wireText: Data(count: 31).base64EncodedString()))
        XCTAssertNil(SpeechServiceCapability(wireText: Data(count: 33).base64EncodedString()))
        XCTAssertNil(SpeechServiceCapability(wireText: String(repeating: "*", count: 44)))
    }

    // MARK: Taking it at start

    private func pipeEnds() throws -> (read: Int32, write: Int32) {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { throw XCTSkip("no pipe") }
        return (ends[0], ends[1])
    }

    private func write(_ descriptor: Int32, _ bytes: [UInt8]) {
        _ = bytes.withUnsafeBytes { Glue.write(descriptor, $0.baseAddress!, $0.count) }
    }

    private func isOpen(_ descriptor: Int32) -> Bool {
        var info = stat()
        return fstat(descriptor, &info) == 0
    }

    func testTheServiceTakesExactlyThirtyTwoBytesThenTheEnd() throws {
        var generator = SeededGenerator(state: 3)
        let sent = SpeechServiceCapability.mint(using: &generator)
        let (readEnd, writeEnd) = try pipeEnds()
        write(writeEnd, sent.bytes)
        _ = closeDescriptor(writeEnd)
        let result = SpeechServiceBoot.receiveCapability(descriptor: readEnd, clock: StubServiceClock())
        guard case .success(let received) = result else { return XCTFail("\(result)") }
        XCTAssertTrue(received.matches(sent))
        XCTAssertFalse(isOpen(readEnd), "the descriptor is closed after reading")
    }

    func testTheServiceRefusesToRunWithoutTheCapability() throws {
        let clock = StubServiceClock()
        // No descriptor: started as `Vapor --speech-service` by anything but the app.
        let (spare, spareWrite) = try pipeEnds()
        _ = closeDescriptor(spare)
        _ = closeDescriptor(spareWrite)
        XCTAssertEqual(refusal(SpeechServiceBoot.receiveCapability(descriptor: spare, clock: clock)), .noDescriptor)

        // Not a pipe.
        let (peer, other) = try StubPeer.pair()
        XCTAssertEqual(refusal(SpeechServiceBoot.receiveCapability(descriptor: other, clock: clock)), .notAPipe)
        XCTAssertFalse(isOpen(other))
        _ = peer

        // Nothing arrives before the deadline, the writer still open.
        let (silentRead, silentWrite) = try pipeEnds()
        XCTAssertEqual(refusal(SpeechServiceBoot.receiveCapability(descriptor: silentRead, clock: clock, deadlineMs: 0)), .timedOut)
        _ = closeDescriptor(silentWrite)

        // All 32 bytes, but the writer never closes: the end of the pipe is part of the hand-over.
        let (openRead, openWrite) = try pipeEnds()
        write(openWrite, [UInt8](repeating: 7, count: 32))
        XCTAssertEqual(refusal(SpeechServiceBoot.receiveCapability(descriptor: openRead, clock: clock, deadlineMs: 0)), .timedOut)
        _ = closeDescriptor(openWrite)

        // Too few, too many, and none.
        for (count, expected) in [(31, CapabilityRefusal.short(31)), (33, .tooLong), (0, .short(0)), (64, .tooLong)] {
            let (readEnd, writeEnd) = try pipeEnds()
            write(writeEnd, [UInt8](repeating: 1, count: count))
            _ = closeDescriptor(writeEnd)
            XCTAssertEqual(refusal(SpeechServiceBoot.receiveCapability(descriptor: readEnd, clock: clock)), expected, "\(count) bytes")
            XCTAssertFalse(isOpen(readEnd))
        }
    }

    /// The deadline counts by the injected clock, from the call.
    func testTheDeadlineIsTheClocks() throws {
        let clock = MovingClock(step: 1_500)
        let (readEnd, writeEnd) = try pipeEnds()
        write(writeEnd, [1, 2, 3])
        // Each read of the clock moves it 1.5 s: the first poll sees 3 bytes, the next read of
        // the clock is past 2 s.
        XCTAssertEqual(refusal(SpeechServiceBoot.receiveCapability(descriptor: readEnd, clock: clock)), .timedOut)
        _ = closeDescriptor(writeEnd)
    }

    private func refusal(_ result: Result<SpeechServiceCapability, CapabilityRefusal>) -> CapabilityRefusal? {
        if case .failure(let refusal) = result { return refusal }
        return nil
    }

    // MARK: Handing it over

    func testTheLaunchPlanCarriesOneFlagAndNoSecret() throws {
        var generator = SeededGenerator(state: 4)
        let capability = SpeechServiceCapability.mint(using: &generator)
        let plan = try XCTUnwrap(SpeechServiceLaunchPlan(executable: "/Applications/Vapor.app/Contents/MacOS/Vapor", variables: ["LANG=en_US.UTF-8"]))
        XCTAssertEqual(plan.argv, ["/Applications/Vapor.app/Contents/MacOS/Vapor", "--speech-service"])
        XCTAssertEqual(plan.variables, ["LANG=en_US.UTF-8"])
        let hex = capability.bytes.map { String(format: "%02x", $0) }.joined()
        for text in plan.argv + plan.variables {
            XCTAssertFalse(text.contains(capability.wireText))
            XCTAssertFalse(text.contains(hex))
        }
        XCTAssertNil(SpeechServiceLaunchPlan(executable: "Vapor", variables: []))
    }

    /// A child started by the launcher reads the 32 bytes on its descriptor 3, and finds
    /// finds them nowhere else: the child here is `/bin/sh`, which writes what it read, its own
    /// argv, and its variables to a file in a temporary folder.
    func testTheChildGetsTheBytesOnDescriptorThreeOnly() throws {
        let folder = try TemporaryFolder(self)
        let out = folder.sub("child.txt")
        var generator = SeededGenerator(state: 5)
        let capability = SpeechServiceCapability.mint(using: &generator)
        let script = #"exec 2>"$0.err"; od -An -v -tx1 <&3 | tr -d ' \n' > "$0"; echo >> "$0"; echo "$@" >> "$0"; env >> "$0"; true"#
        let plan = SpeechServiceLaunchPlan(executable: "/bin/sh", argv: ["/bin/sh", "-c", script, out, SpeechServiceLaunchPlan.serviceFlag],
                                           variables: ["PATH=/usr/bin:/bin", "SPEECH_TEST=1"])
        let child = try SpeechServiceLauncher.spawn(.onForTesting, plan: plan, capability: capability)
        // The launcher leaves its child unreaped, so the child's process id names no other
        // process until the app has checked the service and reaps it itself.
        var status: Int32 = 0
        var reaped: pid_t = -1
        repeat { reaped = waitpid(child, &status, 0) } while reaped < 0 && errno == EINTR
        XCTAssertEqual(reaped, child, "the caller, not the launcher, reaps the child")
        let lines = try String(contentsOfFile: out, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let hex = capability.bytes.map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(lines.first, hex, "descriptor 3 carried the bytes; \((try? String(contentsOfFile: out + ".err", encoding: .utf8)) ?? "")")
        XCTAssertEqual(lines.dropFirst().first, SpeechServiceLaunchPlan.serviceFlag)
        XCTAssertTrue(lines.contains("SPEECH_TEST=1"))
        XCTAssertFalse(lines.dropFirst().contains { $0.contains(hex) || $0.contains(capability.wireText) }, "nowhere but descriptor 3")
    }

    func testTheLauncherIsOffInTheShippedSwitch() throws {
        let plan = try XCTUnwrap(SpeechServiceLaunchPlan(executable: "/bin/sh", variables: []))
        XCTAssertThrowsError(try SpeechServiceLauncher.spawn(.off, plan: plan, capability: .mint())) {
            XCTAssertEqual($0 as? SpeechServiceLaunchError, .switchedOff)
        }
    }
}

/// A clock that moves on every read.
final class MovingClock: SpeechServiceClock {
    private var now: Int64 = 0
    let step: Int64
    init(step: Int64) { self.step = step }
    func monotonicMs() -> Int64 {
        defer { now += step }
        return now
    }
}

/// The C library's names, apart from the test case's own.
enum Glue {
    static func write(_ descriptor: Int32, _ buffer: UnsafeRawPointer, _ count: Int) -> Int {
        #if canImport(Darwin)
        return Darwin.write(descriptor, buffer, count)
        #else
        return Glibc.write(descriptor, buffer, count)
        #endif
    }
}

extension SpeechServiceCapabilityTests {
    /// A consumed capability or secret is zeroed and matches nothing, not even itself.
    func testAWipedCapabilityMatchesNothing() {
        var generator = SeededGenerator(state: 3)
        let kept = SpeechServiceCapability.mint(using: &generator)
        var wiped = kept
        wiped.wipe()
        XCTAssertEqual(wiped.bytes, [])
        XCTAssertFalse(wiped.matches(kept))
        XCTAssertFalse(kept.matches(wiped))
        XCTAssertTrue(kept.matches(kept), "the copy that was not wiped keeps its own bytes")
    }

    /// `dump` and `Mirror` of every type that holds the capability or a session secret show
    /// neither, not even inside arrays, optionals, the service's outputs, or the service itself.
    func testDumpAndMirrorHideTheBytes() {
        var generator = SeededGenerator(state: 4)
        let capability = SpeechServiceCapability.mint(using: &generator)
        let secret = SpeechSessionSecret.mint(using: &generator)
        let core = SpeechServiceCore(capability: capability, recorder: StubRecorder(), clock: StubServiceClock()) { secret }
        let values: [Any] = [
            capability, [capability], Optional(secret) as Any, SpeechAppRequest.hello(version: 1, capability: capability.wireText),
            SpeechAppRequest.attach(version: 1, session: secret.wireText), SpeechServiceReply.welcome(version: 1, session: secret.wireText, recording: nil),
            [SpeechServiceOutput.send(SpeechConnectionId(1), .welcome(version: 1, session: secret.wireText, recording: nil))], core,
        ]
        for value in values {
            var dumped = ""
            dump(value, to: &dumped)
            let mirrored = Mirror(reflecting: value).children.map { "\($0.label ?? "") \($0.value)" }.joined(separator: " ")
            for text in [dumped, mirrored] {
                for hidden in [capability.wireText, secret.wireText] { XCTAssertFalse(text.contains(hidden), text) }
                XCTAssertFalse(text.contains("bytes"), text)
            }
        }
    }
}
