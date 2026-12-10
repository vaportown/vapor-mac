// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class LandingTests: XCTestCase {
    private func facet(
        phase: String,
        pr: Int64 = 84,
        passed: Int64 = 3,
        total: Int64 = 5,
        detail: String? = nil,
        merge: Bool? = nil
    ) -> JSONValue {
        var object: [String: JSONValue] = [
            "repo": .string("acme/api"),
            "pr": .int(pr),
            "url": .string("https://github.com/acme/api/pull/\(pr)"),
            "phase": .string(phase),
            "checks_passed": .int(passed),
            "checks_total": .int(total),
        ]
        if let detail { object["detail"] = .string(detail) }
        if let merge { object["merge"] = .bool(merge) }
        return .object(object)
    }

    private func session(
        _ id: String,
        state: TaskState = .idle,
        headline: String = "",
        attention: TaskAttention? = nil,
        landing: JSONValue? = nil
    ) -> TaskRecord {
        TaskRecord(
            id: id,
            prompt: "",
            title: id,
            provider: .claude,
            cwd: "/home/dev/src/acme-api",
            project: "acme-api",
            rexSession: "acme-api",
            state: state,
            headline: headline,
            createdAtSecs: 900,
            updatedAtSecs: 1_000,
            attention: attention,
            facets: landing.map { [TaskLanding.facetKey: $0] } ?? [:]
        )
    }

    // MARK: - Facet

    func testLandingFacetDecodesFromTheWireRecord() throws {
        let json = """
        {"id":"s1","prompt":"","title":"fix-ci","provider":"claude","cwd":"/w","project":"w",
         "rex_session":"w","state":"idle","headline":"Ready","created_at_secs":900,"updated_at_secs":1000,
         "facets":{"vapor.landing":{"repo":"acme/api","pr":84,"url":"https://github.com/acme/api/pull/84",
                                    "phase":"checking","checks_passed":3,"checks_total":5}}}
        """
        let record = try JSONDecoder().decode(TaskRecord.self, from: Data(json.utf8))
        XCTAssertEqual(
            record.landing,
            TaskLanding(repo: "acme/api", pr: 84, url: "https://github.com/acme/api/pull/84",
                        phase: .checking, checksPassed: 3, checksTotal: 5, detail: "")
        )
        XCTAssertTrue(record.holdsWorking)
        // The facet survives a round trip, so the projection through the Rust core keeps it.
        let again = try JSONDecoder().decode(TaskRecord.self, from: JSONEncoder().encode(record))
        XCTAssertEqual(again.landing, record.landing)
    }

    func testEveryKnownPhaseAndAnUnknownOneDecode() {
        let phases: [(String, LandingPhase, Bool)] = [
            ("checking", .checking, true),
            ("failed", .failed, true),
            ("merging", .merging, true),
            ("merged", .merged, false),
            ("advisory", .advisory, false),
            ("abandoned", .abandoned, false),
            ("rebasing", .unknown("rebasing"), false),
        ]
        for (raw, phase, holds) in phases {
            let record = session("s", landing: facet(phase: raw, detail: "lint failed"))
            XCTAssertEqual(record.landing?.phase, phase, raw)
            XCTAssertEqual(record.landing?.phase.rawValue, raw)
            XCTAssertEqual(record.landing?.detail, "lint failed")
            XCTAssertEqual(record.holdsWorking, holds, raw)
        }
    }

    func testAbsentOrMalformedFacetIsNoLanding() {
        XCTAssertNil(session("s").landing)
        XCTAssertFalse(session("s").holdsWorking)
        XCTAssertNil(session("s", landing: .string("checking")).landing)
        XCTAssertNil(session("s", landing: .object(["phase": .string("checking")])).landing)
        XCTAssertNil(session("s", landing: .object(["pr": .int(84)])).landing)
        XCTAssertNil(session("s", landing: .object(["pr": .string("84"), "phase": .string("checking")])).landing)
        XCTAssertNil(session("s", landing: facet(phase: "checking", pr: 0)).landing)
        // Only the pull request and phase are needed; counts fall back to zero.
        let partial = session("s", landing: .object(["pr": .int(7), "phase": .string("merging"), "checks_total": .int(-2)]))
        XCTAssertEqual(partial.landing, TaskLanding(pr: 7, phase: .merging))
    }

    // MARK: - Section and mark

    func testSessionStaysUnderWorkingWhileLanding() {
        for (phase, mark) in [("checking", TaskMark.working), ("failed", .failed), ("merging", .working)] {
            let record = session("s", landing: facet(phase: phase))
            XCTAssertEqual(TaskPresentation.section(for: record), .working, phase)
            XCTAssertEqual(TaskPresentation.mark(for: record), mark, phase)
        }
        // A merge the forge refused is marked like a failed check; other reasons are not.
        let refused = session("s", landing: facet(phase: "checking", passed: 5, detail: TaskLanding.mergeRefusedDetail))
        XCTAssertEqual(TaskPresentation.section(for: refused), .working)
        XCTAssertEqual(TaskPresentation.mark(for: refused), .failed)
        XCTAssertEqual(TaskPresentation.mark(for: session("s", landing: facet(phase: "checking", detail: "draft"))), .working)
        // An agent that picked the failure up is working again.
        XCTAssertEqual(TaskPresentation.mark(for: session("s", state: .working, landing: facet(phase: "failed"))), .working)
        for phase in ["merged", "advisory", "abandoned", "rebasing"] {
            let record = session("s", landing: facet(phase: phase))
            XCTAssertEqual(TaskPresentation.section(for: record), .ready, phase)
            XCTAssertEqual(TaskPresentation.mark(for: record), .ready, phase)
        }
        // Without the facet nothing changes.
        XCTAssertEqual(TaskPresentation.section(for: session("s")), .ready)
        XCTAssertEqual(TaskPresentation.mark(for: session("s")), .ready)
    }

    func testLandingNeverOutranksARequestOrReopensAClosedSession() {
        let asking = session(
            "s", state: .waiting,
            attention: TaskAttention(kind: .question, message: "Which branch?", sinceSecs: 950),
            landing: facet(phase: "checking")
        )
        XCTAssertEqual(TaskPresentation.section(for: asking), .needsYou)
        XCTAssertEqual(TaskPresentation.mark(for: asking), .needsYou)
        XCTAssertEqual(TaskPresentation.statusText(asking), "Question: Which branch?")

        let closed = session("s", state: .exited, landing: facet(phase: "checking"))
        XCTAssertEqual(TaskPresentation.section(for: closed), .done)
        XCTAssertEqual(TaskPresentation.mark(for: closed), .done)
        let failed = session("s", state: .failed, landing: facet(phase: "merging"))
        XCTAssertEqual(TaskPresentation.mark(for: failed), .failed)
        let launching = session("s", state: .launching, landing: facet(phase: "checking"))
        XCTAssertEqual(TaskPresentation.mark(for: launching), .launching)
    }

    // MARK: - Meta line

    func testMetaLineSaysWhereThePullRequestStands() {
        func status(_ phase: String, passed: Int64 = 3, total: Int64 = 5, detail: String? = nil) -> String? {
            TaskPresentation.statusText(
                session("s", headline: "Ready", landing: facet(phase: phase, passed: passed, total: total, detail: detail))
            )
        }
        XCTAssertEqual(status("checking"), "Landing #84 · 3/5 checks")
        XCTAssertEqual(status("merging", passed: 5), "Landing #84 · merge queued")
        // Checks that passed with no merge to follow say why, in place of the count.
        XCTAssertEqual(status("checking", passed: 5, detail: "checks passed"), "Landing #84 · checks passed")
        XCTAssertEqual(status("checking", passed: 5, detail: "the merge could not be queued"),
                       "Landing #84 · merge refused")
        XCTAssertEqual(status("checking", passed: 5, detail: "draft"), "Landing #84 · draft")
        XCTAssertEqual(status("merged", detail: "CodeQL failed after the merge"),
                       "Merged #84 · CodeQL failed")
        XCTAssertEqual(status("checking", passed: 0, total: 0), "Landing #84")
        XCTAssertEqual(status("failed", detail: "lint failed on 1a2b3c4"), "Landing #84 · lint failed on 1a2b3c4")
        XCTAssertEqual(status("failed", detail: "lint\n  failed"), "Landing #84 · lint failed")
        XCTAssertEqual(status("failed"), "Landing #84 · a check failed")
        XCTAssertEqual(status("merged"), "Merged #84")
        XCTAssertEqual(status("advisory"), "Merged #84 · checks running")
        // Given up on, or a phase from a newer daemon: the row says what the session last did.
        XCTAssertEqual(status("abandoned"), "Waiting for your next message")
        XCTAssertEqual(status("rebasing"), "Waiting for your next message")

        // A landing vapord only watches never reads as a merge on the way.
        func watching(_ phase: String, passed: Int64 = 3, detail: String? = nil) -> String? {
            TaskPresentation.statusText(session("s", landing: facet(phase: phase, passed: passed, detail: detail, merge: false)))
        }
        XCTAssertEqual(watching("checking"), "Watching #84 · 3/5 checks")
        XCTAssertEqual(watching("checking", passed: 5, detail: "checks passed"), "Watching #84 · checks passed")
        XCTAssertEqual(watching("failed", detail: "Required failed"), "Watching #84 · Required failed")
        XCTAssertEqual(watching("merged"), "Merged #84")
        XCTAssertEqual(session("s", landing: facet(phase: "checking", merge: true)).landing?.merge, true)
        XCTAssertEqual(session("s", landing: facet(phase: "checking")).landing?.merge, true)
        XCTAssertEqual(session("s", landing: facet(phase: "checking", merge: false)).landing?.merge, false)

        let segments = TaskPresentation.metaSegments(
            task: session("fix-ci", headline: "Ready", landing: facet(phase: "checking")), modelLabel: "Opus"
        )
        XCTAssertEqual(segments, .init(place: "acme-api", model: "Opus", status: "Landing #84 · 3/5 checks"))
        XCTAssertEqual(TaskPresentation.landingStatus(session("s", landing: facet(phase: "abandoned"))), nil)
        // The place gives way first, then the model; each keeps three characters.
        XCTAssertEqual(segments.leads, ["acme-api · Opus · ", "acme-… · Opus · ", "acm… · Opus · ", "Opus · ", ""])
        let long = TaskPresentation.MetaSegments(place: "vapor-cloud-relay-worker", model: "GPT-5.2 Codex", status: "x")
        XCTAssertEqual(long.leads.first, "vapor-cloud-relay-worker · GPT-5.2 Codex · ")
        XCTAssertEqual(long.leads[1], "vapor-cloud-rela… · GPT-5.2 Codex · ")
        XCTAssertEqual(long.leads.suffix(4), ["vap… · GPT-5… · ", "vap… · GPT… · ", "GPT… · ", ""])
        XCTAssertEqual(TaskPresentation.MetaSegments(place: "", model: "", status: "x").leads, [""])

        XCTAssertEqual(
            TaskPresentation.metaLine(
                task: session("fix-ci", headline: "Ready", landing: facet(phase: "checking")),
                modelLabel: "Opus"
            ),
            "acme-api · Opus · Landing #84 · 3/5 checks"
        )
        XCTAssertEqual(
            TaskPresentation.metaLine(task: session("fix-ci", headline: "Ready", landing: facet(phase: "merged")), modelLabel: nil),
            "acme-api · Merged #84"
        )
        // A session that picked its work back up reports the pull request too.
        XCTAssertEqual(
            TaskPresentation.statusText(session("s", state: .working, headline: "Fixing lint", landing: facet(phase: "failed", detail: "lint failed"))),
            "Landing #84 · lint failed"
        )
    }

    func testRowFlashesOnAPhaseChangeButNotOnACheckPassing() {
        let three = session("s", landing: facet(phase: "checking", passed: 3))
        let four = session("s", landing: facet(phase: "checking", passed: 4))
        let failed = session("s", landing: facet(phase: "failed", detail: "lint failed"))
        let merged = session("s", landing: facet(phase: "merged"))
        XCTAssertEqual(TaskPresentation.changeSignal(for: three), TaskPresentation.changeSignal(for: four))
        XCTAssertNotEqual(TaskPresentation.changeSignal(for: four), TaskPresentation.changeSignal(for: failed))
        XCTAssertNotEqual(TaskPresentation.changeSignal(for: failed), TaskPresentation.changeSignal(for: merged))
        // Rows with no landing, or one that shows nothing, flash on the mark alone as before.
        XCTAssertEqual(TaskPresentation.changeSignal(for: session("s")), TaskMark.ready.rawValue)
        XCTAssertEqual(TaskPresentation.changeSignal(for: session("s", landing: facet(phase: "abandoned"))), TaskMark.ready.rawValue)
        XCTAssertEqual(TaskPresentation.changeSignal(for: session("s", state: .working)), TaskMark.working.rawValue)
    }

    // MARK: - Groups

    func testRehomeMovesLandingSessionsFromReadyToTheFrontOfWorking() {
        var groups = TaskGroups()
        groups.working = [session("work", state: .working)]
        groups.ready = [
            session("ready"),
            session("checking", landing: facet(phase: "checking")),
            session("merged", landing: facet(phase: "merged")),
            session("failed", landing: facet(phase: "failed")),
        ]
        let rehomed = TaskPresentation.rehomeLanding(groups)
        XCTAssertEqual(rehomed.working.map(\.id), ["checking", "failed", "work"])
        XCTAssertEqual(rehomed.ready.map(\.id), ["ready", "merged"])
        XCTAssertEqual(TaskPresentation.rehomeLanding(rehomed), rehomed)

        var plain = TaskGroups()
        plain.working = [session("work", state: .working)]
        plain.ready = [session("ready")]
        XCTAssertEqual(TaskPresentation.rehomeLanding(plain), plain)
    }

    private func assertRehomed(_ bridge: VaporAppCoreBridge, file: StaticString = #filePath, line: UInt = #line) {
        let sessions = [
            session("checking", landing: facet(phase: "checking")),
            session("work", state: .working),
            session("ready"),
            session("merged", landing: facet(phase: "merged")),
            session("closed", state: .exited, landing: facet(phase: "merging")),
        ]
        let groups = bridge.sessionGroups(sessions, query: "")
        XCTAssertEqual(groups.working.first?.id, "checking", file: file, line: line)
        XCTAssertEqual(Set(groups.working.map(\.id)), ["checking", "work"], file: file, line: line)
        XCTAssertEqual(Set(groups.ready.map(\.id)), ["ready", "merged"], file: file, line: line)
        XCTAssertEqual(groups.done.map(\.id), ["closed"], file: file, line: line)
        XCTAssertTrue(groups.needsYou.isEmpty, file: file, line: line)
        // The projected row is the original record, facet included.
        XCTAssertEqual(groups.working.first?.landing?.pr, 84, file: file, line: line)

        // Once the pull request merges, the same session is listed under Ready.
        let after = [session("checking", landing: facet(phase: "merged", passed: 5))] + sessions.dropFirst()
        let merged = bridge.sessionGroups(after, query: "")
        XCTAssertEqual(merged.working.map(\.id), ["work"], file: file, line: line)
        XCTAssertEqual(Set(merged.ready.map(\.id)), ["checking", "ready", "merged"], file: file, line: line)
    }

    func testSessionGroupsRehomeThroughTheLinkedCore() {
        #if os(macOS)
        XCTAssertTrue(VaporAppCoreBridge.shared.isNativeRustCoreLoaded)
        #endif
        assertRehomed(VaporAppCoreBridge.shared)
    }

    func testSessionGroupsRehomeThroughTheSwiftFallback() {
        let bridge = VaporAppCoreBridge(explicitLibraryPath: "/nonexistent/libvapor_app_core.dylib")
        XCTAssertFalse(bridge.isNativeRustCoreLoaded)
        assertRehomed(bridge)
    }
}
