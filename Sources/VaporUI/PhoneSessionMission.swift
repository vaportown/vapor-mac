// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporTabLink

/// One QR, one selected wrapper, one proposal. A missing receipt leaves the
/// decision with the local editor on Mac. There is no phone resend action.
// spec[impl mission.keep.no-copy] spec[impl mission.domain.prompt-into]
@MainActor @Observable final class PhoneSessionMissionLink {
    typealias State = NearbySessionMission.State
    private let task: TaskRecord
    private let access: PhoneMissionAccess.Schedule
    private let selected: @MainActor @Sendable () -> Bool
    private var peer: (any PhoneScheduleChannel)?
    private var identity: Data?
    private var draftIdentity: Data?
    private var visit = UUID()
    private var requested = false
    private var closed = false
    private(set) var action: NearbySessionMission.Offer?
    private(set) var outcome: State?
    private(set) var match = ""
    private(set) var busy = false
    private(set) var interrupted = false
    private(set) var draft = ""

    init(task: TaskRecord, access: PhoneMissionAccess.Schedule, current: @escaping @MainActor @Sendable () -> Bool) {
        self.task = task
        self.access = access
        selected = current
    }

    var active: Bool { !closed && access.current() && selected() && NearbySessionMission.eligible(task) }

    var canScan: Bool {
        active && !busy && action == nil && (outcome == nil || outcome == .declined || outcome == .changed)
    }

    var canPropose: Bool {
        guard active, !busy, let action, peer?.current == true, outcome == nil else { return false }
        return action.action == .keep || NearbySessionMission.reviewablePrompt(draft)
    }

    func edit(_ text: String) {
        guard !busy, active, action?.action == .prompt else { return }
        draft = text
        draftIdentity = text.isEmpty ? nil : identity
    }

    private func binding() async throws -> Data {
        guard active, !Task.isCancelled, let owner = try await access.owner(), active,
              !Task.isCancelled else { throw CancellationError() }
        return try NearbySessionMission.binding(task, owner: owner)
    }

    func connect(_ code: String) async {
        guard canScan else { return }
        disconnect()
        let epoch = visit
        busy = true
        outcome = nil
        interrupted = false
        do {
            guard code.utf8.count < 128, code.hasPrefix(ReviewPurpose.sessionMission.prefix) else {
                throw CancellationError()
            }
            let key = try await binding()
            guard epoch == visit else { return }
            guard draftIdentity == nil || draftIdentity == key else { leave(); return }
            let channel = try access.connectSession(key, code)
            identity = key
            peer = channel
            channel.onClose = { [weak self] in self?.failed(epoch) }
            let nonce = UUID()
            let reply = try await channel.preview(MissionWire.encode(nonce)) { [weak self] value in
                guard let self, epoch == self.visit else { return }
                self.match = value
            }
            guard epoch == visit, !Task.isCancelled, active, channel.current, !match.isEmpty else {
                throw CancellationError()
            }
            action = try NearbySessionMission.Offer.read(reply, request: nonce)
            busy = false
        } catch { failed(epoch) }
    }

    func propose(_ displayed: NearbySessionMission.Offer, draft text: String) async {
        guard canPropose, let action, action == displayed, SessionIdentity.same(text, draft),
              let peer, let identity else { return }
        busy = true
        let epoch = visit
        do {
            let proposal = try action.propose(action.action == .prompt ? draft : nil)
            let bytes = try MissionWire.encode(proposal)
            guard try await binding() == identity, visit == epoch, active, peer.current else { throw CancellationError() }
            requested = true
            let data = try await peer.confirm(bytes)
            guard visit == epoch, active, !Task.isCancelled else { throw CancellationError() }
            let state = try proposal.receipt(data)
            requested = false
            outcome = state
            if state != .declined && state != .changed { draft = ""; draftIdentity = nil }
            disconnect()
        } catch { failed(epoch) }
    }

    private func failed(_ epoch: UUID) {
        guard visit == epoch else { return }
        interrupted = true
        disconnect()
    }

    private func disconnect() {
        visit = UUID()
        if requested { outcome = .unconfirmed }
        requested = false
        peer?.onClose = nil
        peer?.close()
        peer = nil
        identity = nil
        action = nil
        match = ""
        busy = false
    }

    func leave() {
        closed = true
        disconnect()
        draft = ""
        draftIdentity = nil
    }
}

#if os(iOS)
public struct PhoneSessionMission: View {
    private let task: TaskRecord
    private let access: PhoneMissionAccess.Schedule
    private let current: @MainActor @Sendable () -> Bool
    @State private var opened = false

    public init(task: TaskRecord, access: PhoneMissionAccess.Schedule, current: @escaping @MainActor @Sendable () -> Bool) {
        self.task = task
        self.access = access
        self.current = current
    }

    public var body: some View {
        if NearbySessionMission.eligible(task), current(), access.current() {
            Button("Review Mission with Mac") {
                guard current(), access.current() else { return }
                opened = true
            }
            .frame(minHeight: 44)
            .accessibilityIdentifier("vapor.kept.open")
            .sheet(isPresented: $opened) {
                PhoneSessionMissionSheet(task: task, access: access, current: current)
            }
        }
    }
}

private struct PhoneSessionMissionSheet: View {
    let task: TaskRecord
    let access: PhoneMissionAccess.Schedule
    @State private var link: PhoneSessionMissionLink
    @State private var scan: UUID?
    @State private var failed = false
    @FocusState private var editing: Bool
    @Environment(\.scenePhase) private var scene
    @Environment(\.dismiss) private var dismiss

    init(task: TaskRecord, access: PhoneMissionAccess.Schedule, current: @escaping @MainActor @Sendable () -> Bool) {
        self.task = task
        self.access = access
        _link = State(initialValue: PhoneSessionMissionLink(task: task, access: access, current: current))
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text("Session Mission").font(.headline)
                Spacer()
                if editing {
                    Button("Done") { editing = false }.frame(minHeight: 44)
                        .accessibilityIdentifier("vapor.kept.done")
                } else {
                    Button("Close") { stop() }.frame(minHeight: 44)
                        .accessibilityIdentifier("vapor.kept.close")
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(verbatim: task.title).font(.headline).lineLimit(3)
                    if let outcome = link.outcome {
                        Text(status(outcome)).accessibilityIdentifier("vapor.kept.result")
                    } else if link.interrupted || failed {
                        Text("Couldn’t connect. Open this session on your Mac and scan a fresh Mission code.")
                    }
                    if !link.match.isEmpty {
                        Text(verbatim: "Compare on Mac · " + link.match)
                            .font(.body.monospaced()).accessibilityIdentifier("vapor.kept.match")
                    }
                    if link.busy {
                        Text(link.action == nil ? "Connecting to your Mac…" : "Review the action on your Mac. Approve only if the codes match.")
                            .accessibilityIdentifier("vapor.kept.wait")
                    } else if let action = link.action {
                        request(action)
                    } else if link.canScan {
                        pairing
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(16)
        .background(VaporTheme.panelBg)
        .foregroundStyle(VaporTheme.ink)
        .buttonStyle(VaporActionButtonStyle(variant: .secondary))
        .privacySensitive()
        .onChange(of: scene) { _, next in
            if next == .background || (next != .active && scan == nil) { stop() }
        }
        .onChange(of: link.active) { _, active in if !active { stop() } }
        .onDisappear { scan = nil; link.leave() }
    }

    private func stop() {
        scan = nil
        link.leave()
        dismiss()
    }

    @ViewBuilder private var pairing: some View {
        if let id = scan {
            access.scan({ code in
                guard scan == id, scene == .active, link.canScan else { return }
                scan = nil
                Task { await link.connect(code) }
            }, {
                guard scan == id else { return }
                scan = nil
                failed = true
            })
            .frame(height: 236)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            Button("Cancel scan") { scan = nil }.frame(minHeight: 44)
        } else {
            Text("On your Mac, open this session’s Mission and choose Review with iPhone. Your Mac must approve each request.")
            Button("Scan Mission code") { failed = false; scan = UUID() }
                .frame(minHeight: 44)
                .accessibilityIdentifier("vapor.kept.scan")
        }
    }

    @ViewBuilder private func request(_ action: NearbySessionMission.Offer) -> some View {
        if action.action == .keep {
            Text("Keep this session and its history in a Mission. The running session stays in place and no new work starts.")
        } else {
            TextField("New work in this Mission", text: Binding(get: { link.draft }, set: { link.edit($0) }), axis: .vertical)
                .lineLimit(3...8)
                .padding(10)
                .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 8))
                .focused($editing)
                .accessibilityIdentifier("vapor.kept.prompt")
            if !link.draft.isEmpty && !NearbySessionMission.reviewablePrompt(link.draft) {
                Text("Use up to 8,192 bytes. Remove hidden direction marks or control characters, or shorten repeated quotes.")
            } else {
                Text("Your Mac will see the complete prompt. New work can use your harness and fuel after approval.")
            }
        }
        Button(action.action == .keep ? "Ask Mac to keep session" : "Review prompt on Mac") {
            guard scene == .active else { return }
            let draft = link.draft
            editing = false
            Task { await link.propose(action, draft: draft) }
        }
        .frame(minHeight: 44)
        .disabled(!link.canPropose)
        .accessibilityIdentifier("vapor.kept.propose")
    }

    private func status(_ state: NearbySessionMission.State) -> String {
        switch state {
        case .kept: "Session kept. No new work started."
        case .queued: "Prompt queued on your Mac."
        case .waiting: "Waiting for a free slot."
        case .started: "Work started."
        case .stopped: "The prompt stopped before launch."
        case .changed: "The session or Mission changed. Review it on your Mac before scanning again."
        case .declined: "Your Mac declined. Nothing was submitted."
        case .unconfirmed: "No receipt. Check the Mission on your Mac before trying again."
        }
    }
}
#endif
