import Foundation
import XCTest
import VaporMacCore
@testable import VaporApp

/// No render, replay, journey, or test may read or write the person's marks file.
final class SessionMarksLocationTests: XCTestCase {
    private let renderRuns: [[String]] = [
        ["Vapor", "--render-marketing", "/tmp/out"],
        ["Vapor", "--render-snapshots", "/tmp/out"],
    ]

    func testRenderAndJourneyRunsResolveNoFile() {
        for arguments in renderRuns {
            XCTAssertNil(SessionMarksStore.appURL(arguments: arguments, environment: [:]))
            XCTAssertNil(SessionMarksStore.appURL(arguments: arguments,
                                                  environment: ["VAPOR_MAC_MARKS_PATH": "/tmp/marks.json"]))
        }
        XCTAssertNil(SessionMarksStore.appURL(arguments: ["Vapor"], environment: ["VAPOR_MAC_MENU_BAR_JOURNEY": "/tmp/out"]))
        XCTAssertNil(SessionMarksStore.appURL(arguments: ["Vapor"], environment: [:]), "a test run is never given the real file")
    }

    @MainActor
    func testRendererStoresKeepTheirMarksInMemory() {
        let real = SessionMarksFile.defaultURL()
        let marketing = MarketingRenderer.makeStore(nowSecs: 1_765_000_000, accounts: [], tasks: [])
        let snapshot = SnapshotRenderer.makeStore(nowSecs: 1_765_000_000, page: .pool, tasks: [])
        let plain = PoolStore(environment: ["VAPOR_MAC_LOG_PATH": "/dev/null"], allowConnections: false)
        for store in [marketing, snapshot, plain] {
            XCTAssertNil(store.marks.fileURL)
            XCTAssertNotEqual(store.marks.fileURL?.standardizedFileURL, real.standardizedFileURL)
        }
        // A change in a render store writes nothing anywhere.
        let task = TaskRecord(id: "t", prompt: "", title: "t", provider: .claude, cwd: "/w", project: "api",
                              rexSession: "", state: .working, headline: "", createdAtSecs: 1, updatedAtSecs: 1)
        marketing.marks.archive(task)
        marketing.marks.noteProjects(in: [task])
        XCTAssertTrue(marketing.marks.isArchived(task))
        XCTAssertNil(marketing.marks.fileURL)
    }
}
