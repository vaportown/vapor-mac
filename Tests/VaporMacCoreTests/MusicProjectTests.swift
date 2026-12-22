// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class MusicProjectTests: XCTestCase, @unchecked Sendable {
    private func project(_ score: String, model: String = "Private Studio") throws -> MusicProject {
        // Keep the long score in Swift through encoding, including the 64 KiB rejection case.
        let fields: [String: JSONValue] = [
            "version": .int(1), "score": .string(score),
            "credits": .array([.object([
                "section": .int(0), "part": .string("keys"), "source": .string("self-reported"), "model": .string(model)
            ])])
        ]
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try MusicProject(bytes: encoder.encode(fields))
    }

    // spec[verify app.music.project]
    func testPlayerPathLengthCountsTheEncodedScoreAndPrefix() throws {
        let punctuation = "!$&'()*+,-./:;=@[]^_|~<>\"\u{60}{}"
        let score = "v19.Étude/A=1♯" + punctuation
        let encoded = "v19.%C3%89tude/A=1%E2%99%AF!$&'()*+,-./:;=@[]%5E_|~%3C%3E%22%60%7B%7D"
        let short = String(repeating: "1", count: 6_144 - "/music/".utf8.count - encoded.utf8.count)
        let exact = try project(score + short)
        XCTAssertEqual(exact.playerLink, "https://vapor.town/music/" + encoded + short)
        XCTAssertEqual(exact.score, score + short)
        XCTAssertEqual(exact.title, "Étude")
        XCTAssertEqual(exact.credits, "Private Studio · self-reported")
        let long = try project(score + short + "1")
        XCTAssertEqual(long.playerLink, "https://vapor.town/music/play/#/" + encoded + short + "1")
        XCTAssertFalse(try XCTUnwrap(long.playerLink).contains("Private"))
        XCTAssertEqual(try MusicProject(bytes: long.bytes).score, long.score)
    }

    func testUnsafePathsRemainUnshareableEvenForLongScores() throws {
        // Each sharp needs nine ASCII bytes in a player URL.
        let music = String(repeating: "♯", count: 684)
        XCTAssertTrue(try XCTUnwrap(project("v19.Spring/A=" + music).playerLink).contains("/play/#/"))
        for path in [".", "..", "..\u{301}/../", "part\\other"] {
            XCTAssertNil(try project("v19.Spring/" + path + "/A=" + music).playerLink)
        }
        for path in ["%2e", "?query", "#private", "\n", "\u{202E}", " ", "\u{7f}", "\u{81}", "\u{a0}", "\u{feff}"] {
            XCTAssertThrowsError(try project("v19.Spring/" + path + "/A=" + music))
        }
        XCTAssertThrowsError(try project("v19.A/A=1", model: "Private\nOwner"))
        let duplicate = Data(#"{"version":1,"score":"v19.First/A=1","sco\u0072e":"v19.Other/A=2","credits":[]}"#.utf8)
        XCTAssertThrowsError(try MusicProject(bytes: duplicate))
        XCTAssertThrowsError(try project("v19.A/A=" + String(decoding: Data(repeating: UInt8(ascii: "1"), count: 65_536), as: UTF8.self)))
        XCTAssertThrowsError(try MusicProject(bytes: Data(repeating: 32, count: MusicProject.limit + 1)))
    }
}
