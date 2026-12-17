// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

struct IOSMissionAutomationSettings: View {
    let store: IOSPoolStore
    @State private var expanded = false
    @State private var error: String?
    private let actions = IOSMissionAutomations.shared

    var body: some View {
        if !store.isPreview && store.isSignedIn {
            let grants = actions.available
            IOSGroup(title: "Mission actions") {
                ForEach(grants) { grant in
                    VStack(alignment: .leading, spacing: 6) {
                        Text("\(grant.action.title) · \(grant.label)").font(IOSType.bodyBold)
                        Text("\(store.state.hostName(for: grant.host) ?? grant.host) · \(grant.missionID)")
                        Text("Expires \(grant.expires.formatted(date: .abbreviated, time: .shortened))")
                        if let date = grant.lastRequested {
                            Text("Last request \(date.formatted(date: .abbreviated, time: .shortened))")
                        }
                        Button("Revoke action") {
                            do { try actions.revoke(grant.id); error = nil }
                            catch { self.error = MissionAutomationError.storage.localizedDescription }
                        }
                        .buttonStyle(.ios(.destructive))
                    }
                    .font(IOSType.meta)
                    .padding(14)
                    IOSRowDivider()
                }
                if let error { Text(error).font(IOSType.caption).foregroundStyle(VaporTheme.err).padding(14) }
                IOSActionRow(title: expanded ? "Cancel" : "Allow an action…") { expanded.toggle() }
                if expanded {
                    MissionPermissionForm(client: store.client, hosts: store.state.hosts) { expanded = false }
                        .id(ForumConnection(mode: store.client.mode, hostId: store.state.selectedHostId))
                        .padding(14)
                } else if !grants.isEmpty {
                    Text("In Shortcuts, choose Request a Mission action. Your device must authenticate. Revocation stops future requests, including automations on this phone. Check Missions for commands already sent.")
                        .font(IOSType.caption).foregroundStyle(VaporTheme.inkMuted).padding(14)
                }
            }
        }
    }
}

private struct MissionPermissionForm: View {
    let client: VaporClient
    let hosts: [HostSummary]
    let close: () -> Void
    @State private var page: MissionPage?
    @State private var earlier: [VaporMission] = []
    @State private var selected: VaporMission?
    @State private var label = ""
    @State private var message: String?
    @State private var loading = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let page {
                Text("Host · \(page.host)").font(IOSType.bodyBold)
                if let selected {
                    review(selected)
                    Button("Choose another Mission") { self.selected = nil; message = nil; label = "" }
                        .buttonStyle(.ios(.ghost))
                } else {
                    let choices = earlier + page.missions.filter { $0.status != .ended }
                    if choices.isEmpty { Text("No active or paused Missions found.").font(VaporFont.reading(14)) }
                    ForEach(choices) { mission in
                        Button { selected = mission } label: {
                            VaporMarkdownPreview(mission.brief.title, size: 14, role: .title,
                                                 suffix: " · " + mission.brief.project)
                        }
                        .buttonStyle(.ios(.secondary, fill: true))
                        .markdownRowActions()
                    }
                    if let cursor = page.nextCursor {
                        VaporNextPage("More Missions", id: cursor, failure: "Couldn’t read more Missions.") {
                            do {
                                let result = try await client.missions(host: page.host, after: cursor)
                                guard !Task.isCancelled, selected == nil, self.page?.nextCursor == cursor else { return }
                                earlier = choices
                                self.page = result
                            } catch {
                                guard !Task.isCancelled, selected == nil, self.page?.nextCursor == cursor else { return }
                                if VaporClientError.canRetryRead(error) { throw error }
                                self.page = nil
                                earlier = []
                                message = "Couldn’t verify access. Choose a host to try again."
                            }
                        }
                    }
                    Button("Choose another host") { self.page = nil; earlier = []; message = nil }.buttonStyle(.ios(.ghost))
                }
            } else {
                Text("Choose a connected host. For a briefing, choose a Mission whose brief asks for one.").font(VaporFont.reading(14))
                if hosts.isEmpty { Text("Connect a host in Settings to load its Missions.").font(VaporFont.reading(14)) }
                ForEach(hosts) { host in
                    Button(host.name) { load(host: host.hostId) }
                        .buttonStyle(.ios(.secondary, fill: true)).disabled(!host.online)
                }
            }
            if loading { ProgressView() }
            if let message { Text(message).font(VaporFont.reading(14)).foregroundStyle(VaporTheme.err) }
        }
        .font(IOSType.body)
        .disabled(loading)
    }

    @ViewBuilder private func review(_ mission: VaporMission) -> some View {
        let brief = mission.brief
        // Keep the reviewed permission input literal, including link destinations.
        Text(verbatim: brief.title).font(IOSType.bodyBold)
        Text("\(brief.project) · \(mission.id)").font(IOSType.meta)
        Text(verbatim: brief.cwd).font(VaporFont.code(12.5))
        Text(verbatim: brief.instructions).font(VaporFont.code(14))
        Text("Daily fuel · \(MissionFuel.format(brief.dailyMicrofuel))")
        Text("For 30 days, Shortcuts and phone triggers can request this action up to once a minute. Resume applies once to this pause.").font(VaporFont.reading(14))
        Text("Vapor sends the command to the host. The Mission can use its fuel and send its work to the AI providers configured there. Trigger details stay on this phone.").font(VaporFont.reading(14))
        TextField("Label shared with Shortcuts", text: $label)
            .autocorrectionDisabled().padding(10).background(VaporTheme.calloutBg, in: RoundedRectangle(cornerRadius: 8))
        if mission.status == .paused {
            allow(.resume, mission)
        } else {
            if brief.wake.kind != .question { allow(.wake, mission) }
            allow(.pause, mission)
        }
    }

    private func allow(_ action: MissionAutomationAction, _ mission: VaporMission) -> some View {
        Button("Allow \(action.title.lowercased())") {
            do {
                let grant = try MissionAutomationGrant(mission: mission, action: action, label: label, now: Date())
                try IOSMissionAutomations.shared.allow(grant, for: client.mode)
                close()
            } catch MissionAutomationError.unavailable {
                message = "Use a unique label of 1 to 48 characters. Revoke a duplicate action or remove one if you have 32."
            } catch { message = MissionAutomationError.storage.localizedDescription }
        }
        .buttonStyle(.ios(.secondary, fill: true))
        .disabled(label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private func load(host: String) {
        loading = true
        message = nil
        Task {
            defer { loading = false }
            do { page = try await client.missions(host: host) }
            catch { message = "Could not load Missions. Check the host connection and try again." }
        }
    }
}
