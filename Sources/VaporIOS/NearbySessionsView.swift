// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporML
import VaporTabLink
import VaporUI
import VisionKit

struct NearbySessionsButton: View {
    let store: IOSPoolStore
    @State private var presented = false

    var body: some View {
        Button { presented = true } label: {
            Label("Nearby sessions", systemImage: "iphone.and.arrow.forward")
                .font(VaporFont.bold(15)).frame(maxWidth: .infinity, minHeight: 44)
        }
        .accessibilityIdentifier("ios.nearby.open")
        .fullScreenCover(isPresented: $presented) { NearbySessionsView(store: store) }
    }
}

private extension PhoneSessions.Row {
    var label: String {
        if review { return "Review on Mac" }
        switch status {
        case "working": return "Working"
        case "needs_you": return "Needs you"
        case "waiting": return "Waiting for usage"
        default: return "Ready"
        }
    }
    var details: String {
        [client, model?.capitalized, effort, branch].compactMap { $0 }.joined(separator: " · ")
    }
    var color: Color {
        if review || status == "needs_you" { return VaporTheme.warn }
        return status == "working" ? VaporTheme.accent : VaporTheme.ok
    }
}

private struct NearbySessionsView: View {
    let store: IOSPoolStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var phone: PhoneSessions.Phone?
    @State private var list: PhoneSessions.Board?
    @State private var selected: PhoneSessions.Row?
    @State private var query = ""
    @State private var scanner = false
    @State private var issue = ""
    @State private var loading = false
    @State private var waiting = false

    private var rows: [PhoneSessions.Row] {
        (list?.sessions ?? []).filter { row in
            query.isEmpty || [row.title, row.details, row.label, row.summary].joined(separator: " ").localizedCaseInsensitiveContains(query)
        }.sorted {
            if $0.review != $1.review { return $0.review }
            if $0.updated != $1.updated { return $0.updated > $1.updated }
            return $0.id < $1.id
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if scanner {
                    IOSTabScanner(scanned: { value in
                        scanner = false
                        do {
                            phone = try PhoneSessions.Phone(code: value)
                            waiting = true
                            issue = ""
                        } catch { issue = "Scan the code under Sessions on iPhone in Mac settings." }
                    }, unavailable: {
                        scanner = false
                        issue = "Allow camera access in Settings to scan the Mac code."
                    })
                    .accessibilityLabel("Tap the code on your Mac")
                    Button("Cancel scan") { scanner = false }.frame(minHeight: 44)
                } else if list == nil {
                    pairing
                } else {
                    VaporSmoothScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            if !issue.isEmpty { Text(issue).foregroundStyle(VaporTheme.warn) }
                            if rows.isEmpty {
                                ContentUnavailableView(query.isEmpty ? "No open sessions" : "No matching sessions",
                                                       systemImage: "text.bubble")
                            }
                            ForEach(rows) { row in
                                Button { selected = row } label: {
                                    VStack(alignment: .leading, spacing: 7) {
                                        HStack {
                                            Text(row.label).foregroundStyle(row.color)
                                            Spacer()
                                            Text(Date(timeIntervalSince1970: Double(row.updated)), style: .relative)
                                                .foregroundStyle(.secondary)
                                        }.font(VaporFont.regular(13))
                                        Text(row.title).font(VaporFont.bold(17)).lineLimit(3)
                                        if !row.summary.isEmpty && row.summary != row.title {
                                            Text(row.summary).font(VaporFont.reading(15)).lineLimit(3)
                                        }
                                        Text(row.details).font(VaporFont.regular(13)).foregroundStyle(.secondary).lineLimit(2)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle()).padding(.vertical, 6)
                                }.buttonStyle(.plain)
                                Divider()
                            }
                        }.padding(.horizontal, 18)
                    }
                    .searchable(text: $query, prompt: "Find sessions, branches, or clients")
                    .toolbar { Button("Refresh", systemImage: "arrow.clockwise") { Task { await refresh() } } }
                }
            }
            .navigationTitle("Nearby sessions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { disconnect(); dismiss() }
                }
                if phone != nil {
                    ToolbarItem(placement: .primaryAction) { Button("Disconnect") { disconnect() } }
                }
            }
            .navigationDestination(item: $selected) { row in
                if let list {
                    NearbyConversation(store: store, host: list.host, row: row, phone: phone)
                        .id(row.id)
                }
            }
            .task(id: phase == .active && selected == nil && phone != nil) {
                while phase == .active, selected == nil, phone != nil, !Task.isCancelled {
                    await refresh()
                    do { try await Task.sleep(for: .seconds(waiting ? 2 : 8)) } catch { break }
                }
            }
        }
        .tint(VaporTheme.accent)
        .privacySensitive()
        .overlay { if phase != .active { VaporTheme.panelBg.ignoresSafeArea() } }

    }

    private var pairing: some View {
        VaporSmoothScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Image(systemName: "laptopcomputer.and.iphone").font(.largeTitle).foregroundStyle(VaporTheme.accent)
                if let phone {
                    Text("Confirm this code on your Mac").font(VaporFont.bold(22))
                    Text(phone.number).font(VaporFont.bold(30)).tracking(3)
                    Text("In Vapor settings, choose Allow this iPhone only if both codes match.")
                    ProgressView("Waiting for your Mac")
                } else {
                    Text("Reply from your iPhone").font(VaporFont.bold(24))
                    Text("Open Vapor on your Mac. In Settings, choose Pair iPhone under Sessions on iPhone.")
                    Text("Keep both devices on the same network. You can read and reply to all open sessions for up to eight hours. End access in Mac settings.")
                    Button {
                        guard DataScannerViewController.isSupported else {
                            issue = "This device can’t scan the code. You can try the practice session."
                            return
                        }
                        scanner = true
                    } label: {
                        Label("Scan Mac code", systemImage: "qrcode.viewfinder").frame(maxWidth: .infinity, minHeight: 38)
                    }
                    .buttonStyle(.borderedProminent)
                    Button("Try a practice session") {
                        list = NearbyExample.board
                        selected = list?.sessions.first
                    }
                    .accessibilityIdentifier("ios.nearby.practice")
                }
                if !issue.isEmpty { Text(issue).foregroundStyle(VaporTheme.warn) }
            }
            .font(VaporFont.reading(17)).padding(24)
            .frame(maxWidth: 620, alignment: .leading)
        }
    }

    private func refresh() async {
        guard let phone, !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let result = try await phone.request(.snapshot(session: nil))
            guard phone === self.phone, !Task.isCancelled else { return }
            if case .unavailable = result, waiting { return }
            guard case let .board(value) = result, value.matches(host: list?.host, row: nil) else {
                throw PhoneSessions.Failure.offline
            }
            issue = ""
            waiting = false
            list = value
        } catch {
            if !Task.isCancelled, phone === self.phone {
                issue = "Mac unavailable. Check Local Network access, Wi-Fi, and sharing in Vapor. Disconnect to pair again."
            }
        }
    }

    private func disconnect() {
        phone?.close()
        phone = nil
        list = nil
        query = ""
        issue = ""
        waiting = false
    }
}

// spec[impl session.live.phone] spec[impl session.timeline.composer]
private struct NearbyConversation: View {
    let store: IOSPoolStore
    let practice: Bool
    @Environment(\.scenePhase) private var phase
    @State private var reader: PhoneSessionReader
    @State private var discard = false
    @State private var showEarlier = false
    @FocusState private var focused: Bool

    init(store: IOSPoolStore, host: String, row: PhoneSessions.Row, phone: PhoneSessions.Phone?) {
        self.store = store
        practice = phone == nil
        _reader = State(initialValue: PhoneSessionReader(host: host, row: row, phone: phone))
    }

    var body: some View {
        VaporSmoothScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if practice { Text("Practice session · No messages leave this device").foregroundStyle(.secondary) }
                Text(reader.row.title).font(VaporFont.bold(21))
                Text(reader.row.details).font(VaporFont.regular(14)).foregroundStyle(.secondary)
                if let board = reader.board {
                    conversation(board)
                    ForEach(board.panels, id: \.scope) { panel in
                        NearbyViewPanel(panel: panel, offline: reader.offline)
                            .id([board.host, reader.row.id, String(reader.row.started),
                                 panel.scope.rawValue, panel.title, panel.unit ?? ""])
                    }
                } else if !reader.offline {
                    ProgressView("Reading conversation")
                }
            }
            .textSelection(.enabled)
            .frame(maxWidth: 720, alignment: .leading)
            .padding(18)
        }
        .scrollDismissesKeyboard(.interactively)
        .toolbar { Button("Refresh", systemImage: "arrow.clockwise") { Task { await reader.refresh() } } }
        .safeAreaInset(edge: .bottom, spacing: 0) { composer }
        .navigationTitle(reader.row.label)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: phase) {
            guard phase == .active else { reader.stopVoice(); return }
            while !Task.isCancelled {
                await reader.refresh()
                do { try await Task.sleep(for: .seconds(reader.queued || reader.row.status == "working" ? 4 : 9)) }
                catch { break }
            }
        }
        .task(id: phase == .active ? reader.pendingID : nil) {
            if phase == .active, let id = reader.pendingID { await reader.follow(id) }
        }
        .onDisappear { reader.stopVoice() }
        .confirmationDialog("Discard this draft? Any reply already sent may reach the session.", isPresented: $discard) {
            Button("Discard draft", role: .destructive) { reader.discardUnconfirmed() }
        }
    }

    @ViewBuilder private func conversation(_ board: PhoneSessions.Board) -> some View {
        let moments = board.moments
        let asked = moments.lastIndex { $0.kind == .asked }
        let said = moments.lastIndex { $0.kind == .said }
        let latest = moments.lastIndex { $0.kind == .update }
        if let asked {
            block("Latest request", moments[asked])
        }
        if let latest, latest > (said ?? -1), latest > (asked ?? -1) {
            block("Progress", moments[latest])
        }
        if let said {
            block(said < (asked ?? -1) ? "Previous response" : "Latest response", moments[said])
        } else {
            Text("No response recorded yet.").foregroundStyle(.secondary)
        }
        let earlier = moments.indices.filter { i in
            i != asked && i != said && !(i == latest && i > (said ?? -1) && i > (asked ?? -1))
        }
        if !earlier.isEmpty {
            DisclosureGroup("Earlier messages", isExpanded: $showEarlier) {
                ForEach(earlier, id: \.self) { index in
                    let moment = moments[index]
                    block(moment.kind == .asked ? "Request" : (moment.kind == .said ? "Response" : "Progress"), moment)
                }
            }
        }
        if !board.chapters.isEmpty {
            DisclosureGroup("Chapters · \(board.chapters.count)") {
                ForEach(board.chapters.reversed(), id: \.number) { chapter in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(chapter.title).font(VaporFont.bold(16))
                        VaporMarkdown(chapter.summary, size: 16)
                    }.padding(.vertical, 8)
                }
            }
        } else if !reader.row.summary.isEmpty {
            DisclosureGroup("Session summary") { VaporMarkdown(reader.row.summary, size: 16) }
        }
    }

    private func block(_ title: String, _ moment: PhoneSessions.Moment) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            HStack {
                Text(title).font(VaporFont.bold(15))
                Spacer()
                if moment.at > 0 && !practice {
                    Text(Date(timeIntervalSince1970: Double(moment.at)), style: .time)
                        .font(VaporFont.regular(13)).foregroundStyle(.secondary)
                }
            }
            if moment.kind == .asked {
                Text(verbatim: moment.text).font(VaporFont.reading(17)).fixedSize(horizontal: false, vertical: true)
            } else {
                VaporMarkdown(moment.text, size: 17).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var composer: some View {
        @Bindable var model = reader
        return VStack(alignment: .leading, spacing: 7) {
            Divider()
            if reader.offline {
                Text("Mac unavailable. Showing the last conversation.").foregroundStyle(VaporTheme.warn)
            } else if reader.row.review {
                Text("Review the pending request on your Mac before replying.")
            } else if reader.board != nil && reader.delivery == .idle && !reader.voiceBusy && reader.offer == nil {
                Text("This session can’t take a reply yet. You can draft one here.")
            }
            if reader.storageFailed { Text("Can’t save this draft. Reopen the session after unlocking your phone.") }
            deliveryStatus
            if !reader.notice.isEmpty { Text(reader.notice).accessibilityLabel(reader.notice) }
            if reader.recording {
                Text(reader.preview.isEmpty ? "Listening…" : reader.preview).lineLimit(2)
            } else if reader.finishing { ProgressView("Finishing dictation") }
            if reader.pending {
                Text(reader.text).lineLimit(3).textSelection(.enabled)
                HStack {
                    Button("Check delivery") { Task { await reader.check(cancel: false) } }
                    Spacer()
                    if reader.queued {
                        Button("Cancel queued reply") { Task { await reader.check(cancel: true) } }
                    } else if reader.delivery == .unconfirmed {
                        Button("Discard draft", role: .destructive) { discard = true }
                    }
                }.disabled(reader.sending).frame(minHeight: 44)
            } else {
                TextField("Reply to \(reader.row.client)", text: $model.text, axis: .vertical)
                    .focused($focused).lineLimit(1...5).font(VaporFont.reading(17))
                    .textFieldStyle(.roundedBorder).disabled(reader.voiceBusy || reader.sending)
                    .accessibilityIdentifier("ios.nearby.reply")
                if !reader.text.isEmpty && !PhoneSessions.canSend(reader.text.trimmingCharacters(in: .whitespaces)) {
                    Text("Use one line up to 500 bytes. Omit @ and commands starting with /, !, #, or Vapor:.")
                        .foregroundStyle(VaporTheme.warn)
                }
                HStack(spacing: 12) {
                    microphone
                    Text("\(reader.text.utf8.count)/500").foregroundStyle(.secondary).monospacedDigit()
                    Spacer()
                    if let offer = reader.offer {
                        ForEach(offer.timings, id: \.self) { timing in
                            Button(practice ? "Practice" : (timing == .steer ? "Steer" : timing == .queue ? "Queue" : "Send")) {
                                focused = false
                                Task { await reader.send(timing, seen: offer) }
                            }.buttonStyle(.borderedProminent).disabled(!reader.canSend)
                        }
                    }
                    if focused { Button("Done") { focused = false } }
                }
            }
        }
        .font(VaporFont.regular(13))
        .padding(.horizontal, 14).padding(.bottom, 6)
        .frame(maxWidth: .infinity)
        .background {
            Rectangle().fill(.regularMaterial)
            if !reader.pending && !reader.voiceBusy && !reader.sending {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { focused = true }
                    .accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder private var deliveryStatus: some View {
        switch reader.delivery {
        case .idle: EmptyView()
        case .sending: ProgressView("Sending reply").controlSize(.small)
        case .waiting: ProgressView("Waiting for the session").controlSize(.small)
        case .queued: Label("Queued for the next turn", systemImage: "clock")
        case .confirming: ProgressView("Confirming submission").controlSize(.small)
        case .submitted: Label("Submitted to \(reader.row.client)", systemImage: "checkmark.circle.fill")
        case .unconfirmed:
            Label("Delivery unconfirmed. Check the conversation before sending again.",
                  systemImage: "exclamationmark.triangle").foregroundStyle(VaporTheme.warn)
        }
    }

    @ViewBuilder private var microphone: some View {
        if reader.readyForSpeech {
            Button {
                if reader.recording { reader.stopVoice() }
                else { focused = false; Task { await reader.startVoice(store) } }
            } label: {
                Image(systemName: reader.recording ? "stop.circle.fill" : "mic.fill")
                    .font(.title2).frame(width: 44, height: 44)
            }
            .accessibilityLabel(reader.recording ? "Stop dictation" : "Dictate reply")
            .disabled(reader.finishing || reader.sending)
        } else if reader.downloading {
            ProgressView()
        } else {
            Button("Get voice") { Task { await reader.installSpeech() } }
        }
    }
}
