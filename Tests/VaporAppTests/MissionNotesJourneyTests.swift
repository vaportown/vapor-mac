// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import AppKit
import Observation
import SwiftUI
import XCTest
import VaporMacCore
@testable import VaporApp
@testable import VaporUI

@MainActor
final class MissionNotesJourneyTests: XCTestCase {
    typealias Destination = MeetingNoteSource.Destination
    let mission = FieldSubject(kind: .mission, id: "welcome", host: "studio", project: "app")

    private func session(_ id: String, host: String = "studio", project: String = "app",
                         cwd: String = "/work/app", account: String = "owner", start: UInt64 = 5) throws -> Destination {
        let title = id == "welcome-copy" ? "Review the welcome copy" : "Check the invitation link"
        let task = TaskRecord(id: id, prompt: title, title: title, provider: .codex, cwd: cwd, project: project,
                              rexSession: "review", accountId: account, sessionId: id, state: .working,
                              headline: "Reviewing the first screen", createdAtSecs: start, updatedAtSecs: 100, hostId: host)
        return try XCTUnwrap(Destination(task, scope: FieldSubject(task, mode: .local(.defaultLocal), hosts: [])))
    }

    // spec[verify app.notes.open] spec[verify app.panel.built-ins+2]
    func testSessionChoicesRequireOneSubjectOnTheSameHostAndProject() throws {
        let current = try session("welcome-copy")
        let other = try session("invite")
        let choices = [current, other, try session("invite", host: "other"), try session("extra", project: "App")]
        XCTAssertEqual(MissionNotesPanel.choices(for: mission, in: choices).map(\.id), [current.id, other.id])
        XCTAssertEqual(MissionNotesPanel.choices(for: mission, in: choices + [current]).map(\.id), [other.id])
        let mixed = try XCTUnwrap(Destination(try session("welcome-copy", host: "other").task,
                                               scope: FieldSubject(kind: .session, id: "welcome-copy", host: "studio", project: "app")))
        XCTAssertTrue(MissionNotesPanel.choices(for: mission, in: [mixed]).isEmpty)
        for project in ["*", " ", "App"] {
            let unknown = FieldSubject(kind: .mission, id: "welcome", host: "studio", project: project)
            XCTAssertTrue(MissionNotesPanel.choices(for: unknown, in: Array(choices.prefix(2))).isEmpty)
        }
        for replacement in [try session("welcome-copy", cwd: "/work/new"), try session("welcome-copy", account: "second"),
                            try session("welcome-copy", start: 9), try session("welcome-copy", host: "other")] {
            XCTAssertNil(MissionNotesPanel.resolve(current, in: [replacement, other]))
        }
        XCTAssertTrue(MissionNotesPanel.resolve(current, in: [other, current])?.matches(current) == true)
        XCTAssertEqual(ConversationPanel.App.builtIns, [.forum, .browser, .music, .links, .notes, .files])
        let phone = try XCTUnwrap(ConversationPanel.phone(mission).selectingOnPhone(.notes))
        XCTAssertEqual(phone.focus, "notes")
        XCTAssertNil(phone.tabs.last?.target)
        XCTAssertNil(phone.adding(.custom))
    }

    @MainActor @Observable
    fileprivate final class Visit {
        var choices: [Destination] = []
        var listings = 0
        var reads = 0
        var edits = 0
        var panel: ConversationPanel?
    }

    // spec[verify app.notes.open] spec[verify field.agent.visibility+2]
    // spec[verify app.panel.discovery] spec[verify field.panel.above-title]
    func testOpenSessionNotesFromAMissionAndWithdrawTheSession() throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        XCTAssertEqual(NSApplication.shared.activationPolicy(), .prohibited)
        VaporFonts.register()
        let server = MissionTestProtocol.host
        server.reset()
        defer { server.reset() }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MissionTestProtocol.self]
        let transport = URLSession(configuration: config)
        defer { transport.invalidateAndCancel() }
        let client = VaporClient(mode: .local(.defaultLocal), session: transport, useNativeTransport: false)
        let model = MissionWorkspaceModel(client: client, host: "studio")
        let url = try XCTUnwrap(URL(string: "https://example.invalid/api/relay/v1/missions/welcome?host_id=studio"))
        let (status, response) = try server.respond(URLRequest(url: url))
        XCTAssertEqual(status, 200)
        model.current = try MissionWire.decode(VaporMission.self, from: response)
        model.screen = .detail
        XCTAssertEqual(model.current.map(FieldSubject.init), mission)
        let project = ProjectInfo(name: "app", path: "/work/app", activeRexSession: false, hostId: "studio")
        let folder = ProcessInfo.processInfo.environment["VLINT_WALK_DIR"].map { URL(fileURLWithPath: $0) }
        let scratch = temporarySnapshotURL()
        let current = try session("welcome-copy")
        let second = try session("invite")
        let replacement = try session("welcome-copy", start: 9)
        let transcript = "Keep the invitation link above the fold."
        let title = "Welcome review"
        let key = UUID()
        var draft = MeetingNote(subject: current.subject, id: key, title: title, transcript: transcript, source: .mac,
                                timing: .init(start: Date(timeIntervalSince1970: 1_765_000_600),
                                              end: Date(timeIntervalSince1970: 1_765_004_809)))
        draft.created_at = 1_765_004_811
        let note = draft
        for width in [320, 560] {
            let visit = Visit()
            visit.choices = [current, second, try session("remote", host: "other"), try session("outside", project: "site")]
            let service = MeetingNoteSource(device: .mac, sessions: { visit.choices }, save: { _, _ in
                XCTFail("Opening a saved note must not save a draft.")
            }, list: { scope in
                XCTAssertEqual(scope, current.subject)
                visit.listings += 1
                var row = note
                row.transcript = nil
                return [row]
            }, read: { scope, id in
                XCTAssertEqual(scope, current.subject)
                XCTAssertEqual(id, note.id)
                visit.reads += 1
                return note
            }, forget: { _, _ in XCTFail("Reading a note must not delete it.") })
            let scope = mission
            let panel = ConversationPanelSource(host: "studio", generation: 1) { subject, edit in
                XCTAssertEqual(subject, scope)
                if let edit {
                    visit.edits += 1
                    XCTAssertEqual(edit.tabs.map(\.app), visit.edits == 1 ? [] : [.notes])
                    XCTAssertNil(edit.tabs.first?.target)
                    let data = try JSONEncoder().encode(edit)
                    let text = String(decoding: data, as: UTF8.self)
                    for privateValue in [note.id, current.subject.id, title, transcript] {
                        XCTAssertFalse(text.contains(privateValue))
                    }
                    var response = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                    response["revision"] = visit.edits + 1
                    let value = try ConversationPanel.read(JSONSerialization.data(withJSONObject: response), for: subject)
                    visit.panel = value
                    return value
                }
                if let value = visit.panel { return value }
                // A shared tab can claim an exact private note ID. It grants no access.
                let data = Data("""
                {"host_id":"studio","kind":"mission","id":"welcome","revision":1,"focus":"agent",
                 "tabs":[{"id":"agent","app":"notes","title":"Notes","target":"\(note.id)"}]}
                """.utf8)
                return try ConversationPanel.read(data, for: subject)
            }
            let size = CGSize(width: width, height: 780)
            let view = MissionPageView(journey: model, fromGrid: true, projects: [project], fieldClient: client)
                .environment(\.conversationPanelSource, panel)
                .environment(\.meetingNotes, service)
                .environment(\.panelSizes, PanelSizes())
                .environment(\.scenePhase, .active)
                .environment(\.accessibilityEnabled, true)
                .environment(VaporOverlayCoordinator())
                .frame(width: size.width, height: size.height)
                .background(VaporTheme.panelBg).preferredColorScheme(.dark)
                .transaction { $0.disablesAnimations = true }
            func image(_ key: String) -> URL { folder?.appendingPathComponent("mission-notes-\(width)-\(key).png") ?? scratch }
            try SnapshotRenderer.renderPNG(view: view, to: image("return"), size: size) { host in
                XCTAssertEqual(host.window?.isVisible, false)
                @MainActor func control(_ id: String) throws -> AnyObject {
                    do { return try SnapshotRenderer.element(in: host, id: id, enabled: true, timeout: .seconds(5)) }
                    catch {
                        XCTFail("Missing \(id) at \(width) after \(visit.edits) tab edits and \(visit.listings) note lists.")
                        try capture("missing")
                        throw error
                    }
                }
                @MainActor func press(_ id: String) throws {
                    XCTAssertEqual(try control(id).accessibilityPerformPress?(), true, id)
                }
                @MainActor func capture(_ key: String) throws {
                    try SnapshotRenderer.writePNG(host, to: image(key), size: size)
                }
                let pick = "vapor.mission.notes.session.welcome-copy"
                let open = "vapor.notes.open.welcome-copy." + note.id
                _ = try control(pick)
                XCTAssertEqual(visit.listings, 0)
                XCTAssertEqual(visit.reads, 0)
                try SnapshotRenderer.rejectChapterText([title, transcript], in: host)
                try capture("choose")
                let close = try SnapshotRenderer.element(in: host, text: "Close Notes", enabled: true)
                XCTAssertEqual(close.accessibilityPerformPress?(), true)
                _ = try control("vapor.panel.app.notes")
                try capture("apps")
                try press("vapor.panel.app.notes")
                _ = try control(pick)
                XCTAssertEqual(visit.edits, 2)
                XCTAssertEqual(visit.listings, 0)
                try press(pick)
                _ = try control(open)
                XCTAssertEqual(visit.listings, 1)
                XCTAssertEqual(visit.reads, 0)
                try capture("list")
                try press(open)
                _ = try SnapshotRenderer.element(in: host, text: transcript, timeout: .seconds(5))
                try capture("read")
                visit.choices = [replacement, second]
                _ = try SnapshotRenderer.element(in: host, text: "That session is unavailable. Choose a session to read its notes.")
                try SnapshotRenderer.rejectChapterText([title, transcript], in: host)
                try capture("withdrawn")
                visit.choices = [current, second]
                _ = try control(pick)
                XCTAssertEqual(visit.reads, 1)
                XCTAssertEqual(visit.listings, 1)
                try SnapshotRenderer.rejectChapterText([title, transcript], in: host)
                try press(pick)
                _ = try control(open)
                try press("vapor.mission.notes.back")
                _ = try control(pick)
                XCTAssertEqual(visit.listings, 2)
                XCTAssertEqual(visit.reads, 1)
                XCTAssertEqual(visit.edits, 2)
            }
        }
        XCTAssertTrue(server.evidence().0.isEmpty)
    }
}
#endif
