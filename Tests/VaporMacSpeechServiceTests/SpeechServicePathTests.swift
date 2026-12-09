import Foundation
import XCTest
@testable import VaporMacCore

/// A service built with defaults cannot find a real folder: it has no paths and refuses,
/// before it reads a byte or makes a file. Every test gives its paths inside a temporary
/// folder. (The capture folder's source check also holds the service's files to no folder
/// lookup, no home folder, and no environment or defaults read.)
final class SpeechServicePathTests: XCTestCase {
    func testADefaultServiceCannotResolveARealPath() throws {
        let configuration = SpeechServiceConfiguration()
        XCTAssertNil(configuration.paths)
        var generator = SeededGenerator(state: 31)
        XCTAssertThrowsError(try SpeechServiceRunner(.onForTesting, configuration: configuration,
                                                     capability: SpeechServiceCapability.mint(using: &generator), verifier: StubVerifier(),
                                                     recorder: StubRecorder(), clock: StubServiceClock())) {
            XCTAssertEqual($0 as? SpeechServiceError, .pathsNotGiven)
        }
        // The entry refuses before it reads the capability: the descriptor stays unread.
        var ends: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&ends), 0)
        defer { _ = closeDescriptor(ends[1]) }
        XCTAssertThrowsError(try SpeechServiceBoot.start(.onForTesting, configuration: configuration, descriptor: ends[0], verifier: StubVerifier(),
                                                         recorder: StubRecorder(), clock: StubServiceClock())) {
            XCTAssertEqual($0 as? SpeechServiceStartFailure, .service(.pathsNotGiven))
        }
        var info = stat()
        XCTAssertEqual(fstat(ends[0], &info), 0, "the descriptor was not touched")
        _ = closeDescriptor(ends[0])
    }

    func testOnlyAnAbsolutePlainFolderIsAPath() {
        for text in ["", "relative/state", "~/.local/state/vapor", "/a/../b", "/a/./b", "/", "/a\u{0}b"] {
            XCTAssertNil(SpeechServicePaths(stateFolder: text), text)
        }
        XCTAssertEqual(SpeechServicePaths(stateFolder: "/tmp//x/")?.socketPath, "/tmp/x/speech.sock")
    }

    func testTheShippedSwitchMakesNothing() throws {
        let folder = try TemporaryFolder(self)
        let paths = try XCTUnwrap(SpeechServicePaths(stateFolder: folder.sub("state")))
        XCTAssertThrowsError(try SpeechServiceRunner(.off, configuration: SpeechServiceConfiguration(paths: paths), capability: .mint(),
                                                     verifier: StubVerifier(), recorder: StubRecorder(), clock: StubServiceClock())) {
            XCTAssertEqual($0 as? SpeechServiceError, .switchedOff)
        }
        XCTAssertThrowsError(try SpeechSocketListener.open(.off, paths: paths))
        XCTAssertEqual(folder.names(), [])
    }
}
