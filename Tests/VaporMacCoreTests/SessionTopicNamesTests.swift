// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
@testable import VaporMacCore

final class SessionTopicNamesTests: XCTestCase {
    private func document(_ title: String, project: String = "", inputs: [String] = []) -> SessionTopicNames.Document {
        SessionTopicNames.Document(title: title, project: project, inputs: inputs)
    }

    // spec[verify session.grid.topics]
    func testPhrasesDistinguishGroupsSharingAProjectAndCommonTerms() {
        let topics = ["a": 5, "b": 5, "c": 1, "d": 1]
        let documents = [
            "a": document("Compare invoice exports", project: "studio"),
            "b": document("Fix invoice exports", project: "studio"),
            "c": document("Compare invoice totals", project: "studio"),
            "d": document("Fix invoice totals", project: "studio")
        ]
        let expected = [5: "Invoice exports", 1: "Invoice totals"]
        XCTAssertEqual(SessionTopicNames.names(for: topics, documents: documents), expected)
        let reversed = Dictionary(uniqueKeysWithValues: topics.reversed().map { ($0.key, $0.value) })
        XCTAssertEqual(SessionTopicNames.names(for: reversed, documents: documents), expected)
    }

    func testRepeatedSummaryWordsHaveOneVoteAndUsefulContextCanNameSparseTitles() {
        let noisy = String(repeating: "meeting notes ", count: 20)
        let documents = [
            "a": document("Add API retries", inputs: [noisy, noisy]),
            "b": document("Fix API retries"),
            "c": document("", inputs: ["Photo captions", "Saved album"]),
            "d": document("Update", inputs: ["Photo captions", "Reviewed draft"])
        ]
        let names = SessionTopicNames.names(for: ["a": 0, "b": 0, "c": 1, "d": 1], documents: documents)
        XCTAssertEqual(names, [0: "API retries", 1: "Photo captions"])
    }

    func testSharedWorkAcrossProjectsAndProjectFallback() {
        let documents = [
            "a": document("Sort cards with the keyboard", project: "kitchen"),
            "b": document("Move tracks with the keyboard", project: "sound"),
            "c": document("Routes", project: "night-train"),
            "d": document("Station signs", project: "night-train")
        ]
        let names = SessionTopicNames.names(for: ["a": 0, "b": 0, "c": 1, "d": 1], documents: documents)
        XCTAssertEqual(names, [0: "Keyboard", 1: "Night train"])
    }

    func testNamesFavorTheSubjectSharedByTheTitleAndChapter() {
        let docs = [
            "a": document("Group nearby map pins", inputs: ["Map pins at several zoom levels"]),
            "b": document("Sync chapter marks between devices", inputs: ["The reader saves a place by chapter."])
        ]
        XCTAssertEqual(SessionTopicNames.names(for: ["a": 0, "b": 1], documents: docs),
                       [0: "Map pins", 1: "Chapter marks"])
    }

    func testAProjectDoesNotGiveItsFragmentsToOtherGroups() {
        let docs = ["a": document("", project: "field-guide"), "b": document("", project: "field-guide"),
                    "c": document("Invoice exports")]
        let names = SessionTopicNames.names(for: ["a": 0, "b": 1, "c": 2], documents: docs)
        XCTAssertEqual(names, [0: "Field guide", 1: "Other", 2: "Invoice exports"])
    }

    func testOnlyAssignedSessionsContributeAndTitleChangesReplaceOldNames() {
        let topics = ["a": 3]
        var documents = ["a": document("Fix photo", project: "library"),
                         "b": document("Other project")]
        XCTAssertEqual(SessionTopicNames.names(for: topics, documents: documents), [3: "Photo"])
        documents["a"] = document("Book covers")
        XCTAssertEqual(SessionTopicNames.names(for: topics, documents: documents), [3: "Book covers"])
        XCTAssertEqual(SessionTopicNames.names(for: topics, documents: [:]), [3: "Other"])
        XCTAssertTrue(SessionTopicNames.names(for: [:], documents: documents).isEmpty)
    }

    func testPathsAddressesAndIdentifiersAreNotSplitIntoNames() {
        let unsafe = document("https://example.invalid/footer /tmp/hidden user@example.invalid 127.0.0.1",
                              project: "https://a-private-host.invalid", inputs: [".env deadbeef #31337 ~/local", "\".env\" (.hidden)"])
        XCTAssertEqual(SessionTopicNames.names(for: ["a": 0], documents: ["a": unsafe]), [0: "Other"])
        let mixed = document("Track labels. /tmp/cache")
        XCTAssertEqual(SessionTopicNames.names(for: ["a": 0], documents: ["a": mixed]), [0: "Track labels"])
    }

    func testSharedBoilerplateAndOneOffWordsYieldDistinctNeutralNames() {
        let topics = ["a": 7, "b": 7, "c": 2, "d": 2]
        let docs = ["a": document("Build list"), "b": document("Build picker"),
                    "c": document("Build header"), "d": document("Build sheet")]
        XCTAssertEqual(SessionTopicNames.names(for: topics, documents: docs), [2: "Other 1", 7: "Other 2"])
    }
}
