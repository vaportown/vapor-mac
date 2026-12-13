// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
#if canImport(VaporCoreBindings)
import VaporCoreBindings
#endif
@testable import VaporMacCore

final class SessionProjectionTests: XCTestCase {
    private func row(_ text: String, id: String = "one") -> TaskRecord {
        TaskRecord(id: id, prompt: text, title: text, provider: .claude, cwd: "/w", project: text,
                   rexSession: "", state: .working, headline: text, createdAtSecs: 1, updatedAtSecs: 2,
                   facets: ["sample": .string(text)])
    }

    /// spec[verify sync.compat.released-apps+2]
    func testEquivalentSpellingDoesNotReturnThePreviousPromptOrFacet() throws {
        let bridge = VaporAppCoreBridge(explicitLibraryPath: "/fixture/absent")
        let first = row("café"), second = row("cafe\u{301}")
        _ = bridge.sessionGroups([first], query: "")
        let current = try XCTUnwrap(bridge.sessionGroups([second], query: "").working.first)
        XCTAssertEqual(Array(current.prompt.utf8), Array(second.prompt.utf8))
        XCTAssertEqual(Array(try XCTUnwrap(current.facets["sample"]?.stringValue).utf8), Array(second.prompt.utf8))
    }

    func testSDKListRevisionTracksNestedWritesButPreservesPoolValueSemantics() {
        var state = PoolState(tasks: [row("sample")])
        let original = state
        XCTAssertEqual(original.sessionListRevision, state.sessionListRevision)
        state.accounts = []
        XCTAssertEqual(original.sessionListRevision, state.sessionListRevision)
        state.tasks[0].facets["nested"] = .string("a")
        let edited = state.sessionListRevision
        XCTAssertNotEqual(original.sessionListRevision, edited)
        XCTAssertNil(original.tasks.first?.facets["nested"])
        state.tasks[0].facets.removeValue(forKey: "nested")
        XCTAssertNotEqual(edited, state.sessionListRevision)
        XCTAssertEqual(original, state)
        state.tasks[0].hostId = "café"
        let hosted = state.sessionListRevision
        state.tasks[0].hostId = "cafe\u{301}"
        XCTAssertNotEqual(hosted, state.sessionListRevision)
        state.selectedHostId = "café"
        XCTAssertTrue(state.visibleSessionGroups(query: "").working.isEmpty)
        state.selectedHostId = "cafe\u{301}"
        XCTAssertEqual(state.visibleSessionGroups(query: "").working.count, 1)
        state.tasks.removeAll()
        XCTAssertTrue(state.visibleSessionGroups(query: "").working.isEmpty)
    }

    func testSDKRejectsRepeatedRowsAndBuckets() {
        for string in [
            #"{"sections":[{"bucket":"working","rows":[{"task":{"id":"one"}},{"task":{"id":"one"}}]}]}"#,
            #"{"sections":[{"bucket":"working","rows":[]},{"bucket":"working","rows":[]}]}"#,
            #"{"sections":[{"bucket":"working","rows":[{"task":{"id":"one"}}]},{"bucket":"ready","rows":[{"task":{"id":"one"}}]}]}"#,
        ] {
            var cache = SessionProjectionCache()
            XCTAssertNil(cache.groups([row("sample")], query: "", width: 800) { _, _ in Data(string.utf8) })
        }
    }

    func testSDKInputChangesOnlyWhenRowsChangeAcrossGridMenuAndSearch() {
        var cache = SessionProjectionCache()
        var updates: [Bool] = []
        let result = Data(#"{"sections":[{"bucket":"working","rows":[{"task":{"id":"one"}}]}]}"#.utf8)
        func read(_ task: TaskRecord, _ query: String, _ width: Float) -> TaskGroups? {
            cache.groups([task], query: query, width: width) { _, changed in
                updates.append(changed)
                return result
            }
        }

        let task = row("café")
        for _ in 0..<3 {
            XCTAssertEqual(read(task, "", 800)?.working, [task])
            XCTAssertEqual(read(task, "", 360)?.working, [task])
            XCTAssertEqual(read(task, "café", 800)?.working, [task])
        }
        XCTAssertEqual(updates, [true, false, false])
        _ = read(task, "cafe\u{301}", 800)
        _ = read(task, "café", 800)
        XCTAssertEqual(updates, [true, false, false, false, false], "Only the latest search stays cached per viewport.")
        let changed = row("cafe\u{301}")
        XCTAssertEqual(read(changed, "", 800)?.working.first.map { Data($0.prompt.utf8) }, Data(changed.prompt.utf8))
        XCTAssertEqual(updates.last, true)
        _ = read(task, "", 360)
        XCTAssertEqual(updates.suffix(2), [true, true])
    }

    func testSDKCacheKeepsTheCallersFacetsAndRejectsAmbiguousOrMalformedInput() {
        var cache = SessionProjectionCache()
        var first = row("sample")
        first.facets = ["key": .int(1)]
        var next = first
        next.facets = ["key": .double(1)]
        let result = Data(#"{"sections":[{"bucket":"working","rows":[{"task":{"id":"one"}}]}]}"#.utf8)
        _ = cache.groups([first], query: "", width: 800) { _, _ in result }
        let group = cache.groups([next], query: "", width: 800) { _, _ in result }
        XCTAssertEqual(group?.working.first?.facets, next.facets)
        XCTAssertNil(cache.groups([first, first], query: "", width: 800) { _, _ in result })
        let malformed = Data(#"{"sections":[{"bucket":"working","rows":[{"task":{"id":"one","host_id":1}}]}]}"#.utf8)
        XCTAssertNil(cache.groups([first], query: "", width: 800) { _, _ in malformed })
        XCTAssertNil(cache.groups([first], query: "", width: 800) { _, _ in nil })
        XCTAssertEqual(cache.groups([first], query: "", width: 800) { _, changed in
            XCTAssertTrue(changed, "A failed projection must retry with a complete input.")
            return result
        }?.working, [first])
    }

    func testSDKMissingOrUnknownLabelKeepsAValidOrder() {
        var cache = SessionProjectionCache()
        let first = row("sample")
        let result = Data(#"{"sections":[{"bucket":"working","rows":[{"task":{"id":"one"},"project_label":123}]}]}"#.utf8)
        let groups = cache.groups([first], query: "", width: 360) { _, _ in result }
        XCTAssertEqual(groups?.working, [first])
        XCTAssertEqual(groups?.projectLabels, [:])
    }

    func testSDKCacheSkipsUnboundedResultsAndNonFiniteInput() {
        var cache = SessionProjectionCache()
        let task = row("fixture")
        let result = Data(#"{"sections":[]}"#.utf8)
        var calls = 0
        for _ in 0..<2 {
            _ = cache.groups([task], query: String(repeating: "x", count: 4097), width: 360) { _, _ in
                calls += 1
                return result
            }
        }
        XCTAssertEqual(calls, 2)
        var invalid = task
        invalid.facets["value"] = .double(.nan)
        XCTAssertNil(cache.groups([invalid], query: "", width: 360) { _, _ in
            XCTFail("Non-JSON facets must not reach the SDK.")
            return result
        })
    }

    #if canImport(VaporCoreBindings)
    func testSDKDiscardClearsRowsSearchAndLabelsBeforeAnotherConnection() throws {
        let bridge = VaporAppCoreBridge()
        let surface = try XCTUnwrap(bridge.surface)
        let task = row("sample")
        XCTAssertEqual(bridge.sessionGroups([task], query: "sample").working, [task])
        XCTAssertFalse(bridge.labels(for: [task], width: 360).isEmpty)
        XCTAssertTrue(try surface.sessions(width: 360).contains("sample"))
        bridge.discardSessionProjections()
        let unloaded = try surface.sessions(width: 360)
        XCTAssertFalse(unloaded.contains("sample"))
        XCTAssertFalse(unloaded.contains("one"))
        XCTAssertEqual(bridge.sessionGroups([task], query: "sample").working, [task])
        XCTAssertTrue(try surface.sessions(width: 360).contains("sample"))
        _ = bridge.sessionGroups([], query: "")
        XCTAssertFalse(try surface.sessions(width: 360).contains("sample"))
        _ = bridge.sessionGroups([task], query: String(repeating: "s", count: 4097))
        let oversized = try surface.sessions(width: 360)
        XCTAssertFalse(oversized.contains("ssss"))
        XCTAssertFalse(oversized.contains("sample"))
    }
    #endif
}
