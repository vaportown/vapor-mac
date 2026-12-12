// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

// Linux XCTest sends this case to the main actor. Each test owns its mutable state.
@MainActor
final class ReviewedLocatorImportTests: XCTestCase, @unchecked Sendable {
    private let owner = Data([1])

    private func file(host: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "version": 1, "issuer": "https://vapor.town", "audience": "vapor.sessions.paired.v1",
            "host_id": host, "grant_id": "g-" + String(repeating: "a", count: 32)
        ], options: [.sortedKeys])
    }

    // spec[verify ui.query.owner-class]
    func testFailedOrInterruptedReplacementLeavesTheSavedViewAvailable() async throws {
        let previous = try file(host: "previous")
        let next = try file(host: "replacement")
        enum Fault: CaseIterable { case invalid, unreadable, cancelled, inactive, background, signedOut, changed, locked }
        for fault in Fault.allCases {
            var principal: Data? = owner
            let reader = ReviewedLocatorImport()
            reader.active = true
            let pick = reader.begin(principal: owner)
            var saved = previous
            var attempts = 0
            let work = Task { @MainActor in
                await reader.replace(pick, principal: { principal }, read: {
                    switch fault {
                    case .invalid: return Data("{}".utf8)
                    case .unreadable: throw CocoaError(.fileReadNoPermission)
                    case .cancelled: withUnsafeCurrentTask { $0?.cancel() }
                    case .inactive: reader.active = false
                    case .background: reader.active = false; reader.cancel()
                    case .signedOut: principal = nil
                    case .changed: principal = Data([2])
                    case .locked: break
                    }
                    return next
                }, admit: ReviewedLocatorImport.sessions, save: { value in
                    attempts += 1
                    if fault == .locked { throw CocoaError(.fileWriteNoPermission) }
                    saved = Data(value.utf8)
                })
            }
            let result = await work.value
            switch fault {
            case .invalid, .unreadable, .locked: XCTAssertEqual(result, .failed)
            default: XCTAssertEqual(result, .discarded)
            }
            XCTAssertEqual(attempts, fault == .locked ? 1 : 0)
            XCTAssertNil(reader.intent)
            XCTAssertEqual(ReviewedLocatorImport.sessions(saved), previous)
        }
    }

    func testAFloatVersionCannotReplaceAnIntegerLocator() async throws {
        let previous = try file(host: "previous")
        let next = String(decoding: try file(host: "replacement"), as: UTF8.self)
        let reader = ReviewedLocatorImport()
        reader.active = true
        for number in ["1.00000000000000002", "1.0", "1e0", "1.000000000000000000000000000000000000000000001"] {
            let text = next.replacingOccurrences(of: #""version":1"#, with: #""version":"# + number)
            var saved = previous
            let pick = reader.begin(principal: owner)
            let outcome = await reader.replace(pick, principal: { owner }, read: {
                Data(text.utf8)
            }, admit: ReviewedLocatorImport.sessions, save: { saved = Data($0.utf8) })
            XCTAssertEqual(outcome, .failed, number)
            XCTAssertEqual(saved, previous, number)
            XCTAssertNil(reader.intent)
        }
    }

    func testOnlyTheLatestSelectionCanReplaceTheSavedViewOnce() async throws {
        let reader = ReviewedLocatorImport()
        reader.active = true
        let next = try file(host: "next")
        let earlier = reader.begin(principal: owner)
        var latest: ReviewedLocatorImport.Pick?
        let stale = await reader.replace(earlier, principal: { owner }, read: {
            latest = reader.begin(principal: owner)
            return next
        }, admit: ReviewedLocatorImport.sessions, save: { _ in XCTFail("Superseded selection saved") })
        XCTAssertEqual(stale, .discarded)
        let current = try XCTUnwrap(latest)
        XCTAssertEqual(reader.intent, current.id)
        var writes: [String] = []
        for expected in [ReviewedLocatorImport.Outcome.saved(next), .discarded] {
            let result = await reader.replace(current, principal: { owner }, read: { next },
                                              admit: ReviewedLocatorImport.sessions, save: { writes.append($0) })
            XCTAssertEqual(result, expected)
            XCTAssertNil(reader.intent)
        }
        XCTAssertEqual(writes, [String(decoding: next, as: UTF8.self)])
    }

    func testSignedOutViewFilesStayLocalAndCannotCrossSignIn() async throws {
        let reader = ReviewedLocatorImport()
        reader.active = true
        let next = try file(host: "offline")
        var writes: [Data] = []
        for signedIn in [true, false] {
            let anonymous = Data()
            var device = anonymous
            let pick = reader.begin(principal: anonymous)
            let result = await reader.replace(pick, principal: { device }, read: {
                if signedIn { device = owner }
                return next
            }, admit: ReviewedLocatorImport.sessions, save: { writes.append(Data($0.utf8)) })
            XCTAssertEqual(result, signedIn ? .discarded : .saved(next))
            XCTAssertNil(reader.intent)
        }
        XCTAssertEqual(writes, [next])
    }

    func testOnlyPublicSessionsLocatorsCanReplaceTheSavedView() async throws {
        let raw = try file(host: "test")
        let document = String(decoding: raw, as: UTF8.self)
        XCTAssertEqual(ReviewedLocatorImport.sessions(raw), raw)
        for changed in [
            document.replacingOccurrences(of: "sessions", with: "fuel"),
            document.replacingOccurrences(of: "{", with: #"{"credential":"fixture","#),
            document.replacingOccurrences(of: "{", with: #"{"host_id":"other","#),
            document.replacingOccurrences(of: "g-", with: "f-"),
            document.replacingOccurrences(of: #""version":1"#, with: #""version":true"#),
            document + String(repeating: " ", count: 4096)
        ] {
            XCTAssertNil(ReviewedLocatorImport.sessions(Data(changed.utf8)))
        }
    }
}
