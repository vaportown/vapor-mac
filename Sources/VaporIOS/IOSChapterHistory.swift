// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporTabLink
import VaporUI
import VisionKit

/// A saved row, a Browser pairing, or a reconnect cannot reopen a read grant.
/// spec[impl session.live.revocation] spec[impl session.timeline.live-history]
struct IOSChapterHistory: View {
    let store: IOSPoolStore
    let task: TaskRecord
    let scope: SharedChapterScope
    let visit: UUID
    @Binding var input: IOSPairedInput.Invitation?
    let reading: NearbyReading.Reader
    let files: NearbyFilePreview.Reader
    let detailVisible: @MainActor () -> Bool
    @Environment(\.scenePhase) private var scene
    @State private var scanning = false
    @State private var message: String?
    @State private var code: String?
    @State private var viewer: NearbyHistoryViewer?
    @State private var attempt: UUID?
    @State private var page: SharedChapterHistory?
    @State private var access: SharedChapterAccess?
    @State private var expand: Int?
    @State private var revision = 0

    private struct Activity: Equatable {
        let updated: UInt64
        let state: TaskState
        let headline: String
    }

    private var current: Bool {
        guard store.accountVisit == visit, store.isSignedIn, !store.isPreview,
              !store.state.subscriptionRequired, !store.updateRequired, store.selectedTab == .tasks, detailVisible(),
              store.macChoices.permitsMissionSession(task.hostId), store.sessionActivity.isCurrent(task),
              let row = store.sessionSelection.inspected(in: store.state.filteredTasks),
              row.hasSameArchiveBinding(as: task), SharedChapterScope(row) == scope else { return false }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if current {
                if let page, scene == .active {
                    IOSChapterHistoryCard(page: page, expand: $expand, headline: task.headline)
                    if page.input == nil, task.state.isActive {
                        Text("To reply, choose Continue on iPhone for this session on your Mac, then show its session code.")
                            .font(IOSType.caption).foregroundStyle(VaporTheme.inkMuted)
                    }
                }
                if scanning {
                    Text("Choose Share summaries with iPhone on your Mac. Tap the code for this session on the same Wi-Fi network.")
                        .font(IOSType.reading).foregroundStyle(VaporTheme.ink)
                    IOSTabScanner(scanned: scanned, unavailable: cameraFailed)
                        .frame(height: 240)
                        .clipShape(RoundedRectangle(cornerRadius: IOSMetric.groupRadius))
                        .accessibilityLabel("Scan the summary code on your Mac")
                } else if attempt != nil && page == nil {
                    Text("Reading summaries…").font(IOSType.reading)
                } else if let message {
                    Text(message).font(IOSType.caption).foregroundStyle(VaporTheme.inkMuted)
                }
                if scanning || attempt != nil {
                    Button(page == nil ? "Cancel" : "Close summaries") { stop() }
                        .buttonStyle(.ios(.ghost, fill: true))
                        .accessibilityIdentifier("ios.history.close")
                } else {
                    Button("Read summaries") {
                        guard current, scene == .active else { return }
                        message = nil
                        scanning = true
                        if !DataScannerViewController.isSupported { cameraFailed() }
                    }
                    .buttonStyle(.ios(.secondary, fill: true))
                    .accessibilityIdentifier("ios.history.read")
                    IOSSharedTurn(store: store, task: task, scope: scope, visit: visit, kind: .reply, detailVisible: detailVisible)
                    IOSSharedTurn(store: store, task: task, scope: scope, visit: visit, kind: .png, detailVisible: detailVisible)
                }
            }
        }
        .privacySensitive()
        .onChange(of: current) { _, valid in if !valid { stop() } }
        .onChange(of: Activity(updated: task.updatedAtSecs, state: task.state, headline: task.headline)) {
            revision &+= 1
        }
        .onChange(of: scene) { _, phase in
            // The camera permission sheet can make the scene inactive before the scan.
            if phase == .background || (phase != .active && !scanning) { stop() }
        }
        .onDisappear { stop() }
        .task(id: attempt) { [attempt, code] in
            guard let attempt, let code, self.attempt == attempt, !Task.isCancelled else { return }
            self.code = nil
            await read(attempt, code: code)
        }
    }

    private func stop(_ reason: String? = nil) {
        attempt = nil
        access?.revoke()
        access = nil
        scanning = false
        code = nil
        input = nil
        page = nil
        reading.update(nil)
        files.update(nil)
        expand = nil
        message = reason
        viewer?.onClose = nil
        viewer?.close()
        viewer = nil
    }

    private func cameraFailed() {
        guard scanning else { return }
        stop("Scanning requires a supported camera. Check camera access in Settings and try again.")
    }

    private var ended: String {
        "Sharing ended. Check both devices use the same vapor.town account and local network, then scan a new code."
    }

    private func scanned(_ value: String) {
        guard scanning, scene == .active, current else { return }
        // Leaving the pane can cancel this scan before SwiftUI starts its task.
        store.chapterAccess?.revoke()
        let id = UUID()
        let grant = SharedChapterAccess(scope: scope) { if attempt == id { stop(ended) } }
        access = grant
        store.chapterAccess = grant
        scanning = false
        code = value
        attempt = id
    }

    private func read(_ id: UUID, code: String) async {
        func live() -> Bool {
            attempt == id && !Task.isCancelled && scene == .active && current
        }
        do {
            guard live(), let grant = access, store.chapterAccess === grant,
                  let token = store.cloudToken else { throw CancellationError() }
            let binding = try await scope.binding(owner: store.client.fetchCurrentDeviceUserId(token: token))
            guard live(), store.chapterAccess === grant else { throw CancellationError() }
            let link = try NearbyHistoryViewer(binding: binding, code: code)
            link.onClose = { if attempt == id { stop(ended) } }
            viewer = link
            var refresh: SharedChapterRefresh?
            while live(), store.chapterAccess === grant {
                let file = files.pending, article = reading.pending
                switch refresh?.next(at: .now, expand: expand, revision: revision,
                                     transferring: file != nil || article != nil) ?? .page {
                case .wait:
                    try await Task.sleep(for: .milliseconds(150))
                    continue
                case .block:
                    if let request = file {
                        let bytes = try await link.update(expand: request.index)
                        guard live(), store.chapterAccess === grant else { throw CancellationError() }
                        try files.receive(bytes, for: request)
                    } else if let request = article {
                        let bytes = try await link.update(expand: request.index)
                        guard live(), store.chapterAccess === grant else { throw CancellationError() }
                        try reading.receive(bytes, for: request)
                    }
                    continue
                case .page: break
                }
                let first = expand
                let issued = ContinuousClock.now
                let sent = revision
                let data = try await link.update(expand: first)
                guard live(), store.chapterAccess === grant else { throw CancellationError() }
                let next = try SharedChapterHistory.read(data, requested: first, displaying: expand)
                if let expand, !next.permits(expand) { self.expand = nil }
                reading.update(next.reading)
                files.update(next.preview, folder: next.folder)
                if page != next { page = next }
                if input?.match != next.input {
                    reading.discardEdit()
                    input = nil
                    if let proof = next.input, let host = store.macChoices.host(task.hostId) {
                        input = IOSPairedInput.Invitation(match: proof, host: host) { [weak grant] in
                            guard let grant, store.chapterAccess === grant, attempt == id, scene == .active,
                                  page?.input == proof, current, let row = scope.resolve(in: store.state),
                                  row.state.isActive, let selected = store.macChoices.host(row.hostId)
                            else { return false }
                            return SessionIdentity.same(host.hostId, selected.hostId)
                                && SessionIdentity.same(host.name, selected.name)
                        }
                    }
                }
                // Fold rapid activity into one read per second. A generated
                // summary can arrive without a corresponding activity event.
                let idle = !next.pending && reading.offer == nil && !files.available
                refresh = SharedChapterRefresh(expand: first, revision: sent, issued: issued, received: .now, idle: idle)
            }
        } catch { /* Terminate this read. Another attempt may already be open. */ }
        if attempt == id { stop(ended) }
    }
}

// Keep the shared text inside its read grant. Only report whether the
// visible card already contains the session’s public headline.
struct IOSHistoryShowsHeadline: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

/// spec[impl session.summary.generated+2] spec[impl session.timeline.chapter-reader]
struct IOSChapterHistoryCard: View {
    let page: SharedChapterHistory
    @Binding var expand: Int?
    var headline: String?
    @State private var earlier = false

    private var showsHeadline: Bool {
        guard let headline else { return false }
        return SessionIdentity.same(headline, page.chapters.last?.summary) || SessionIdentity.same(headline, page.latest)
    }

    var body: some View {
        IOSGroup {
            VStack(alignment: .leading, spacing: 10) {
                if let current = page.chapters.last {
                    let same = page.latest != nil && SessionIdentity.same(current.summary, page.latest)
                    chapter(current, title: "Current chapter", sharesLatest: same)
                    if !same {
                        let title = page.pending ? "Turn \(current.last)" : "Latest turn \(current.last)"
                        summary(page.latest, title: title, id: "latest")
                    }
                }
                if page.pending {
                    // The Mac reports a gap without saying whether a helper is running.
                    // spec[impl summary.pending.original]
                    let notice = page.firstMissingTurn.map { "No summary yet for turn \($0)." } ?? "No newer summary yet."
                    Text(verbatim: notice).font(IOSType.caption).foregroundStyle(VaporTheme.inkMuted)
                        .modifier(SummaryShimmer(active: true, repeats: false))
                        .accessibilityIdentifier("ios.history.pending")
                }
            }
            .padding(14)
            if page.chapters.count > 1 {
                IOSRowDivider()
                IOSActionRow(title: earlier ? "Hide earlier chapters" : "Earlier chapters", detail: "\(page.chapters.count - 1)") {
                    earlier.toggle()
                    if !earlier && expand != page.chapters.last?.first { expand = nil }
                }
                .accessibilityIdentifier("ios.history.earlier")
                if earlier {
                    ForEach(page.chapters.dropLast().reversed(), id: \.first) { item in
                        IOSRowDivider()
                        chapter(item, title: item.first == item.last ? "Turn \(item.first)" : "Turns \(item.first)–\(item.last)")
                            .padding(14)
                    }
                    if page.chapters.first?.first != 1 {
                        Text("Older chapters are available on your Mac.").font(IOSType.caption).padding(14)
                    }
                }
            }
        }
        .privacySensitive()
        .preference(key: IOSHistoryShowsHeadline.self, value: showsHeadline)
        .onChange(of: page.chapters.last?.first) { _, current in
            // A new current chapter moves the open turns into the earlier
            // section. Keep that section visible until the person hides it.
            if let expand, expand != current, page.permits(expand) { earlier = true }
        }
    }

    private func chapter(_ item: SharedChapterHistory.Chapter, title: String, sharesLatest: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if sharesLatest {
                let heading = page.pending ? "\(title) and turn \(item.last)" : "\(title) and latest turn \(item.last)"
                summary(item.summary, title: heading, id: "latest")
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("ios.history.chapter.\(item.first)")
            } else {
                summary(item.summary, title: title, id: "chapter.\(item.first)")
            }
            if page.permits(item.first) {
                let expanded = item.first == expand
                Button(expanded ? "Hide turn summaries" : "Show turn summaries") {
                    expand = expanded ? nil : item.first
                }
                .buttonStyle(.ios(.secondary, fill: true))
                .accessibilityIdentifier("ios.history.turns.\(item.first)")
                if expanded {
                    if let turns = item.turns {
                        ForEach(turns.indices, id: \.self) { i in
                            summary(turns[i], title: "Turn \(i + item.first)", id: "turn.\(i + item.first)")
                        }
                    } else {
                        Text("Loading turn summaries…").font(IOSType.caption).foregroundStyle(VaporTheme.inkMuted)
                    }
                }
            } else if item.last > item.first {
                Text("Read this chapter’s turn summaries on your Mac.").font(IOSType.caption)
            }
        }
    }

    private func summary(_ value: String?, title: String, id: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("✦ " + title)
                .font(IOSType.headline)
                .accessibilityLabel(title + " summary")
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("ios.history." + id)
            if let value { VaporMarkdown(value) }
            else { Text("Summary unavailable on this device.").font(IOSType.caption).foregroundStyle(VaporTheme.inkMuted) }
        }
        .fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(VaporTheme.ink)
    }
}
