import XCTest
@testable import VaporApp

/// An update's relaunch waits while a recording is open, and goes ahead once it closes.
@MainActor
final class UpdateRecordingGateTests: XCTestCase {
    func testARelaunchWaitsForTheRecordingToClose() {
        let gate = UpdateRecordingGate()
        var relaunches = 0
        XCTAssertFalse(gate.shouldPostpone { relaunches += 1 }, "no recording: Sparkle relaunches at once")
        gate.recordingOpenChanged(true)
        XCTAssertTrue(gate.shouldPostpone { relaunches += 1 })
        XCTAssertTrue(gate.isHoldingAnUpdate)
        gate.recordingOpenChanged(true)
        XCTAssertEqual(relaunches, 0)
        gate.recordingOpenChanged(false)
        XCTAssertEqual(relaunches, 1)
        XCTAssertFalse(gate.isHoldingAnUpdate)
        gate.recordingOpenChanged(false)
        XCTAssertEqual(relaunches, 1, "the held relaunch runs once")
    }
}
