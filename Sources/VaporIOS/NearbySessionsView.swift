// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import SwiftUI
import UIKit
import VaporMacCore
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
        [client, model, effort, branch].compactMap { $0 }.joined(separator: " · ")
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
                        } catch { issue = "Scan the code from Nearby Sessions on your Mac." }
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
                    .refreshable { await refresh() }
                    .toolbar {
                        Button("Refresh", systemImage: "arrow.clockwise") { Task { await refresh() } }
                            .keyboardShortcut("r", modifiers: .command)
                    }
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
                    Text(phone.number).speechSpellsOutCharacters().font(VaporFont.bold(30)).tracking(3)
                        .monospacedDigit().privacySensitive()
                    Text("On your Mac, allow access only if both codes match.")
                    ProgressView("Waiting for your Mac")
                } else {
                    Text("Reply from this device").font(VaporFont.bold(IOSHomeStyle.title)).accessibilityAddTraits(.isHeader)
                    Text("On your Mac, choose Vapor > Nearby Sessions, then Pair a device.")
                    Text("Keep both devices on the same network. You can read and reply to every open session for up to eight hours. To end access, stop sharing on your Mac.")
                    Button {
                        guard DataScannerViewController.isSupported else {
                            issue = "This device can’t scan the code. You can try the practice session."
                            return
                        }
                        scanner = true
                    } label: {
                        Label("Scan Mac code", systemImage: "qrcode.viewfinder").frame(maxWidth: .infinity, minHeight: IOSHomeStyle.promptLine)
                    }
                    .buttonStyle(.ios(.primary, fill: true))
                    Button("Try a practice session") {
                        list = NearbyExample.board
                        selected = list?.sessions.first
                    }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("ios.nearby.practice")
                    Text("Missing Nearby Sessions? Check for updates in Vapor on your Mac. You can practice offline without a Mac.")
                        .font(IOSType.caption)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("ios.nearby.updateHelp")
                    Divider()
                    Text(CompanionStorePolicy.desktopHelp)
                    IOSDesktopHelp()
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
    @State private var copied: UUID?
    @State private var review: ReplyReview?
    @State private var checkedTurn: UUID?
    @State private var changedTurn: UUID?
    private struct ReplyReview: Hashable {
        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
        func hash(into hasher: inout Hasher) { hasher.combine(id) }

        let id = UUID()
        let seen: PhoneSessions.Editor.Presentation
        let proposal: Proposal?
    }

    private struct Proposal {
        let target: PhoneSessions.ReplyTarget
        let timing: PhoneSessions.Timing

        var title: String {
            switch timing {
            case .reply: "Send reply"
            case .queue: "Queue reply"
            case .steer: "Steer current turn"
            }
        }

        var explanation: String {
            switch timing {
            case .reply: "This reply starts the next turn in this session."
            case .queue: "The session will take this reply after the current turn."
            case .steer: "Steer changes the current turn. Go back to keep writing or queue this for the next turn."
            }
        }
    }
    @State private var showEarlier = false
    @FocusState private var focused: Bool

    init(store: IOSPoolStore, host: String, row: PhoneSessions.Row, phone: PhoneSessions.Phone?) {
        self.store = store
        practice = phone == nil
        _reader = State(initialValue: PhoneSessionReader(host: host, row: row, phone: phone))
    }

    var body: some View {
        let presentation = reader.presentation
        let replyTarget = reader.replyTarget
        VaporSmoothScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if practice { Text("Practice session · No messages leave this device").foregroundStyle(.secondary) }
                Text(reader.row.title).font(VaporFont.bold(IOSHomeStyle.title)).accessibilityAddTraits(.isHeader)
                Text(reader.row.details).font(VaporFont.regular(IOSHomeStyle.label)).foregroundStyle(.secondary)
                if let board = reader.board {
                    conversation(board)
                } else if !reader.offline {
                    ProgressView("Reading conversation")
                }
            }
            .textSelection(.enabled)
            .frame(maxWidth: 720, alignment: .leading)
            .padding(18)
        }
        .scrollDismissesKeyboard(.interactively)
        .refreshable { _ = await reader.refresh() }
        .toolbar {
            if let target = replyTarget, let timing = target.offer.timings.first, !reader.pending {
                Button("Review reply", systemImage: "doc.text.magnifyingglass") {
                    openReview(presentation, target: target, timing: timing)
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(!reader.canSend)
                .accessibilityHint("Read the reply and where it will go before sending")
                .accessibilityIdentifier("ios.nearby.preview")
            }
            Button("Refresh", systemImage: "arrow.clockwise") { Task { _ = await reader.refresh() } }
                .keyboardShortcut("r", modifiers: .command)
        }
        .sensoryFeedback(.success, trigger: reader.delivery) { before, after in
            before != .submitted && after == .submitted
        }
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
        .navigationDestination(item: $review) { item in
            reviewPage(item)
                .task(id: phase) { await followReview(item) }
                .onDisappear { if checkedTurn == item.id { checkedTurn = nil } }
        }
    }

    private func openReview(_ seen: PhoneSessionReader.Presentation, target: PhoneSessions.ReplyTarget,
                            timing: PhoneSessions.Timing) {
        guard phase == .active, review == nil, reader.accepts(seen), reader.canSend,
              target.matches(reader.replyTarget), target.offer.timings.contains(timing) else { return }
        focused = false
        review = ReplyReview(seen: seen, proposal: Proposal(target: target, timing: timing))
    }

    // A pushed page outlives its conversation's refresh task. Check that
    // exact turn again when the page opens or returns to the foreground.
    // Only read the snapshot here. Sending always requires a separate tap.
    private func followReview(_ item: ReplyReview) async {
        guard review?.id == item.id else { return }
        checkedTurn = nil
        guard phase == .active else { return }
        if let id = item.seen.key?.request_id {
            await reader.follow(id)
            return
        }
        guard let shown = item.proposal?.target, changedTurn != item.id else { return }
        while !Task.isCancelled, phase == .active, review?.id == item.id {
            let current = await reader.refresh()
            guard !Task.isCancelled, phase == .active, review?.id == item.id else { return }
            checkedTurn = current && shown.matches(reader.replyTarget) && reader.accepts(item.seen) ? item.id : nil
            if current && checkedTurn == nil {
                changedTurn = item.id
                return
            }
            do { try await Task.sleep(for: .seconds(current || reader.offline ? 4 : 1)) }
            catch { return }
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
                Text(title).font(VaporFont.bold(IOSHomeStyle.reading)).accessibilityAddTraits(.isHeader)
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
        let seen = reader.presentation
        return VStack(alignment: .leading, spacing: IOSHomeStyle.compactGap) {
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
                Text(verbatim: seen.text).lineLimit(2).textSelection(.enabled)
                ViewThatFits(in: .horizontal) {
                    HStack { pendingControls(seen) }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 0) { pendingControls(seen) }
                }
            } else {
                TextField("Reply to \(reader.row.client)", text: $model.text, axis: .vertical)
                    .focused($focused).lineLimit(1...5).font(VaporFont.reading(17))
                    .textFieldStyle(.roundedBorder).disabled(reader.voiceBusy || reader.sending)
                    .accessibilityIdentifier("ios.nearby.reply")
                if !reader.text.isEmpty && !PhoneSessions.canSend(reader.text.trimmingCharacters(in: .whitespaces)) {
                    Text("Use one line up to 500 bytes. Omit @ and commands starting with /, !, #, or Vapor:.")
                        .foregroundStyle(VaporTheme.warn)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        editingTools
                        sendControls(seen).disabled(!reader.canSend)
                    }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .trailing, spacing: IOSHomeStyle.compactGap) {
                        HStack { editingTools }
                        ViewThatFits(in: .horizontal) {
                            HStack { sendControls(seen) }.fixedSize(horizontal: true, vertical: false)
                            VStack(alignment: .trailing) { sendControls(seen) }
                        }.disabled(!reader.canSend)
                    }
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

    @ViewBuilder private func pendingControls(_ seen: PhoneSessionReader.Presentation) -> some View {
        Button {
            review = ReplyReview(seen: seen, proposal: nil)
        } label: {
            Text("Review reply").frame(minHeight: IOSHomeStyle.promptLine)
        }
        .accessibilityHint("Read the full text and see delivery options")
        .accessibilityIdentifier("ios.nearby.review")
        Button {
            Task { await reader.check(cancel: false, seen: seen) }
        } label: {
            Text("Check delivery").frame(minHeight: IOSHomeStyle.promptLine)
        }
        .disabled(reader.sending)
    }

    // The snapshot captured on tap remains readable if a receipt changes
    // during review. A newer reply can never inherit this action.
    private func reviewPage(_ item: ReplyReview) -> some View {
        let seen = item.seen
        let destination = item.proposal?.target.row ?? reader.row
        let stale = seen != reader.presentation || changedTurn == item.id
            || item.proposal?.target.matches(reader.replyTarget) == false
        let value = item.proposal == nil ? seen.text : seen.text.trimmingCharacters(in: .whitespaces)
        return VaporSmoothScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(verbatim: destination.title)
                    .font(VaporFont.bold(IOSHomeStyle.title)).accessibilityAddTraits(.isHeader)
                Text(verbatim: destination.details)
                    .font(VaporFont.regular(IOSHomeStyle.label)).foregroundStyle(.secondary)
                Text(verbatim: value).font(VaporFont.reading(17))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("ios.nearby.review.text")
                Button {
                    UIPasteboard.general.setObjects([value as NSString], localOnly: true, expirationDate: nil)
                    copied = item.id
                } label: {
                    Label(copied == item.id ? "Copied" : "Copy reply", systemImage: "doc.on.doc")
                        .frame(minHeight: IOSHomeStyle.promptLine)
                }
                Divider()
                if item.proposal != nil && reader.offline && changedTurn != item.id {
                    Text("Mac unavailable. Waiting to check the current turn.").foregroundStyle(VaporTheme.warn)
                } else if stale {
                    Text("The conversation or delivery changed. Go back to review the reply again.")
                } else {
                    if reader.storageFailed {
                        Text("Vapor couldn’t save the change. Your draft is still here.").foregroundStyle(VaporTheme.warn)
                    }
                    reviewAction(item)
                }
                Button {
                    guard review?.id == item.id else { return }
                    review = nil
                } label: {
                    Text(seen.key == nil ? "Keep editing" : "Back to session")
                        .frame(minWidth: 44, minHeight: IOSHomeStyle.promptLine).contentShape(Rectangle())
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("ios.nearby.return")
            }
            .frame(maxWidth: 680, alignment: .leading).padding(20)
        }
        .navigationTitle(item.proposal?.timing == .steer ? "Review steering" : "Review reply")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder private func reviewAction(_ item: ReplyReview) -> some View {
        let seen = item.seen
        if let proposed = item.proposal {
            Text(practice ? "Practice only. Your reply stays on this device." : proposed.explanation)
            if checkedTurn != item.id { ProgressView("Checking current turn") }
            Button(practice ? "Finish practice" : proposed.title) {
                guard phase == .active, review?.id == item.id, checkedTurn == item.id,
                      reader.canSend, proposed.target.matches(reader.replyTarget), reader.accepts(seen) else { return }
                review = nil
                Task { await reader.send(proposed.timing, to: proposed.target, seen: seen) }
            }
            .buttonStyle(.ios(.primary))
            .disabled(phase != .active || checkedTurn != item.id || !reader.canSend || !reader.accepts(seen))
            .accessibilityIdentifier("ios.nearby.confirm")
        } else if seen.delivery == .queued || seen.delivery == .waiting {
            Text("If the session hasn’t taken this reply yet, canceling keeps your draft for editing.")
            Button("Cancel queued reply", role: .destructive) {
                guard review?.id == item.id else { return }
                review = nil
                Task { await reader.check(cancel: true, seen: seen) }
            }
            .buttonStyle(.ios(.secondary)).disabled(!reader.accepts(seen))
        } else if seen.delivery == .unconfirmed {
            Text("Discard removes this draft from this device. A reply already sent can still reach the session.")
            Button("Discard draft", role: .destructive) {
                guard review?.id == item.id else { return }
                if reader.discardUnconfirmed(seen) { review = nil }
            }
            .buttonStyle(.ios(.secondary)).disabled(!reader.accepts(seen))
        } else {
            deliveryStatus
        }
    }

    @ViewBuilder private func sendControls(_ seen: PhoneSessionReader.Presentation) -> some View {
        if let target = reader.replyTarget, let first = target.offer.timings.first {
            if target.offer.timings.contains(.steer) {
                Button("Steer…") {
                    openReview(seen, target: target, timing: .steer)
                }
                .buttonStyle(.ios(.secondary))
                .accessibilityHint("Review how to change the current turn")
            }
            Button(practice ? "Practice" : first == .queue ? "Queue" : "Send") {
                if practice {
                    openReview(seen, target: target, timing: first)
                    return
                }
                guard phase == .active, review == nil else { return }
                focused = false
                Task { await reader.send(first, to: target, seen: seen) }
            }
            .buttonStyle(.ios(.primary))
            .accessibilityHint(practice ? "Read this reply without sending it" :
                                first == .queue ? "For the next turn" : "Reply to this session")
            .accessibilityIdentifier("ios.nearby.respond")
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

    @ViewBuilder private var editingTools: some View {
        microphone
        Text("\(reader.text.utf8.count)/500").foregroundStyle(.secondary).monospacedDigit()
            .accessibilityLabel("\(reader.text.utf8.count) of 500 bytes")
        Spacer(minLength: 0)
        if focused {
            Button { focused = false } label: {
                Image(systemName: "keyboard.chevron.compact.down").frame(width: 44, height: 44)
            }
            .accessibilityLabel("Hide keyboard")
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
