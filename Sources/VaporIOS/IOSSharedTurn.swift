// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import SwiftUI
import VaporMacCore
import VaporTabLink
import VaporUI
import VisionKit

private extension NearbyTurn.Kind {
    func control(_ name: String) -> String { (self == .png ? "ios.turnImage." : "ios.turnReply.") + name }
}

/// Each reply or image has its own code and confirmation. It cannot open history,
/// select a library file or authorize any action on the Mac.
// spec[impl session.content.relay-opt-in] spec[impl session.live.revocation]
struct IOSSharedTurn: View {
    let store: IOSPoolStore
    let task: TaskRecord
    let scope: SharedChapterScope
    let visit: UUID
    let kind: NearbyTurn.Kind
    var detailVisible: (@MainActor () -> Bool)?
    @State private var presented = false

    private var fixture: Bool {
        #if DEBUG && targetEnvironment(simulator)
        return store.isPreview && IOSPreview.isTurnFixture(kind)
        #else
        return false
        #endif
    }

    private var current: Bool {
        guard (store.isPreview ? fixture : detailVisible?() == true),
              store.accountVisit == visit, store.isSignedIn,
              store.selectedTab == .tasks, !store.state.subscriptionRequired, !store.updateRequired,
              store.sessionActivity.isCurrent(task), store.macChoices.permitsMissionSession(task.hostId),
              let resolved = scope.resolve(in: store.state),
              let row = store.sessionSelection.inspected(in: store.state.filteredTasks),
              row.hasSameArchiveBinding(as: resolved), SharedChapterScope(row) == scope,
              IOSPairedQuestion.Identity(row, visit: visit) == IOSPairedQuestion.Identity(task, visit: visit)
        else { return false }
        return true
    }

    var body: some View {
        if current {
            Button(kind == .reply ? "Scan original reply" : "Scan turn image") { if current { presented = true } }
                .buttonStyle(.ios(.secondary, fill: true))
                .accessibilityIdentifier(kind.control("scan"))
                .accessibilityHint(kind == .reply ? "Scan a reply code from this session on your Mac." :
                    "Scan an image code from this session on your Mac.")
                .fullScreenCover(isPresented: $presented) {
                    Sheet(store: store, scope: scope, kind: kind, fixture: fixture,
                          current: { current }, dismiss: { presented = false })
                }
                .id(IOSPairedQuestion.Identity(task, visit: visit))
        }
    }

    private struct Sheet: View {
        let store: IOSPoolStore
        let scope: SharedChapterScope
        let kind: NearbyTurn.Kind
        let fixture: Bool
        let current: @MainActor () -> Bool
        let dismiss: () -> Void
        @Environment(\.scenePhase) private var scene
        @Environment(\.verticalSizeClass) private var vertical
        @State private var scanner = UUID()
        @State private var attempt: UUID?
        @State private var code: String?
        @State private var access: SharedChapterAccess?
        @State private var reader: NearbyTurn.Reader?
        @State private var selected: NearbyTurn.Reader.Preview?
        @State private var problem: String?
        @State private var finished = false
        @State private var expanded = true

        // A compact sheet can shrink a 44-point layout below the on-screen tap minimum.
        private func actionStyle(_ variant: IOSButtonVariant = .secondary) -> IOSButtonStyle {
            IOSButtonStyle(variant: variant, fill: true, minimumTouch: IOSMetric.sheetTouch)
        }

        private var scanning: Bool { !finished && attempt == nil && problem == nil }
        private var isReply: Bool { kind == .reply }
        private var ended: String {
            isReply ? "Reply sharing ended. Share the reply again on your Mac to get a new code." :
                "Image sharing ended. Share the image again on your Mac to get a new code."
        }
        private var unreadable: String {
            isReply ? "This reply couldn’t be opened. Check the latest turn and share it again on your Mac." :
                "This PNG couldn’t be opened. Share the image again on your Mac."
        }

        var body: some View {
            VStack(spacing: 0) {
                IOSSheetHeader(title: isReply ? "Original reply" : "Turn image", cancelTitle: "Close",
                               onCancel: { stop(); dismiss() }, minimumTouch: IOSMetric.sheetTouch) { EmptyView() }
                VaporSmoothScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if !current() {
                            Text("This session is unavailable. Check your Mac and reopen the session.")
                        } else if let problem {
                            Text(problem).accessibilityIdentifier(kind.control("problem"))
                            Button(isReply ? "Scan a new reply code" : "Scan a new image code") {
                                guard scene == .active, current() else { return }
                                scanner = UUID()
                                self.problem = nil
                            }
                            .buttonStyle(actionStyle())
                            .accessibilityIdentifier(kind.control("retry"))
                        } else if scanning {
                            scan
                        } else if let reader, let preview = reader.preview, scene == .active {
                            content(reader, preview: preview)
                        } else {
                            Text(isReply ? "Checking reply access…" : "Checking image access…")
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 650, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .padding(IOSMetric.gutter)
                }
            }
            .font(IOSType.reading)
            .foregroundStyle(VaporTheme.ink)
            .background(VaporTheme.panelBg)
            .privacySensitive()
            .onChange(of: current()) { _, valid in if !valid { stop(); dismiss() } }
            .onChange(of: scene) { _, phase in
                if phase == .background || (phase != .active && !scanning) { stop(ended) }
            }
            .onDisappear { stop() }
            .task(id: attempt) { [attempt, code] in
                guard let attempt, let code, self.attempt == attempt, !Task.isCancelled else { return }
                self.code = nil
                await run(attempt, code: code)
            }
        }

        @ViewBuilder private var scan: some View {
            Text(isReply ? "On your Mac, expand the latest turn and choose Share original reply with iPhone. Review the text and allow sharing. Tap its code here using the same vapor.town sign-in and Wi-Fi." :
                    "On your Mac, share one image from this turn. Tap its code in the viewfinder. Use the same vapor.town sign-in and Wi-Fi on both devices.")
                .accessibilityIdentifier(kind.control("instructions"))
            #if DEBUG && targetEnvironment(simulator)
            if fixture {
                Button(isReply ? "Use test reply code" : "Use test image code") { [scanner] in scanned("sample", scanner: scanner) }
                    .buttonStyle(actionStyle())
                    .accessibilityIdentifier(kind.control("sample"))
                Button(isReply ? "Use damaged reply" : "Use damaged image") { [scanner] in scanned("damaged", scanner: scanner) }
                    .buttonStyle(actionStyle())
                    .accessibilityIdentifier(kind.control("damaged"))
                if !isReply {
                    Button("Use test PDF preview") { [scanner] in scanned("page", scanner: scanner) }
                        .buttonStyle(actionStyle())
                        .accessibilityIdentifier(kind.control("page"))
                }
            } else { camera }
            #else
            camera
            #endif
        }

        @ViewBuilder private var camera: some View {
            let failure = "Scanning requires a supported camera. Check camera access in Settings and try again."
            if !store.isPreview, DataScannerViewController.isSupported {
                IOSTabScanner(scanned: { [scanner] in scanned($0, scanner: scanner) },
                              unavailable: { [scanner] in if scanning && self.scanner == scanner { stop(failure) } })
                    .id(scanner)
                    .frame(height: vertical == .compact ? 168 : 300)
                    .clipShape(RoundedRectangle(cornerRadius: IOSMetric.groupRadius))
                    .accessibilityLabel(isReply ? "Scan the reply code on your Mac" : "Scan the image code on your Mac")
            } else {
                Text(failure)
            }
        }

        // spec[impl summary.media.context] spec[impl session.attachment.verified]
        @ViewBuilder private func content(_ reader: NearbyTurn.Reader, preview: NearbyTurn.Reader.Preview) -> some View {
            let layout = vertical == .compact && !isReply
                ? AnyLayout(HStackLayout(alignment: .top, spacing: 18))
                : AnyLayout(VStackLayout(alignment: .leading, spacing: 14))
            layout {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: preview.label).font(IOSType.title).accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier(kind.control("label"))
                    if isReply {
                        Text("Turn summary").font(IOSType.caption).foregroundStyle(VaporTheme.inkMuted)
                    }
                    VaporMarkdown(preview.summary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let image = reader.image {
                    Image(image, scale: 1, label: Text(verbatim: preview.label))
                        .resizable().scaledToFit()
                        .frame(maxWidth: .infinity)
                        .accessibilityIdentifier("ios.turnImage.image")
                } else if let response = reader.response {
                    original(response)
                } else if selected != nil {
                    Text(isReply ? "Opening reply…" : "Opening image…")
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(confirmation(for: preview))
                            .foregroundStyle(VaporTheme.inkMuted)
                            .accessibilityIdentifier(kind.control("scope"))
                        Button(isReply ? "Open original" : "Open image") {
                            guard scene == .active, current(), selected == nil, self.reader === reader,
                                  reader.preview == preview else { return }
                            selected = preview
                        }
                        .buttonStyle(actionStyle(.primary))
                        .accessibilityIdentifier(kind.control("confirm"))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            #if DEBUG && targetEnvironment(simulator)
            if fixture {
                Button("Stop test share") { access?.revoke() }
                    .buttonStyle(actionStyle())
                    .accessibilityIdentifier(kind.control("withdraw"))
            }
            #endif
        }

        // spec[impl summary.reader.disclosure] spec[impl markdown.remote.no-fetch]
        @ViewBuilder private func original(_ response: String) -> some View {
            VStack(alignment: .leading, spacing: 12) {
                Button(expanded ? "Hide original" : "Show original") { expanded.toggle() }
                    .buttonStyle(actionStyle())
                    .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                    .accessibilityIdentifier("ios.turnReply.toggle")
                if expanded {
                    VaporMarkdown(response).fixedSize(horizontal: false, vertical: true)
                    Button("Collapse reply") { expanded = false }
                        .buttonStyle(actionStyle())
                        .accessibilityIdentifier("ios.turnReply.collapse")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        private func scanned(_ value: String, scanner: UUID) {
            guard scanning, self.scanner == scanner, scene == .active, current() else { return }
            guard value.utf8.count <= 128 else { stop(ended); return }
            // The queued scan must retire with this pane, even before .task runs.
            store.chapterAccess?.revoke()
            let id = UUID()
            let grant = SharedChapterAccess(scope: scope) { if attempt == id { stop(ended) } }
            access = grant
            store.chapterAccess = grant
            code = value
            attempt = id
        }

        private func confirmation(for preview: NearbyTurn.Reader.Preview) -> String {
            switch preview.part {
            case .firstPage:
                "Open an image of the first page? The PDF stays on your Mac. Closing this view ends sharing."
            case .firstFrame:
                "Open the first frame? The animation stays on your Mac. Closing this view ends sharing."
            case nil:
                isReply ? "Read this reply from your Mac? This code shares text only. Closing this view ends sharing." :
                    "Open this image from your Mac? Closing this view ends sharing."
            }
        }

        private func stop(_ reason: String? = nil) {
            if reason == nil { finished = true }
            attempt = nil
            code = nil
            selected = nil
            expanded = true
            problem = reason
            reader?.close()
            reader = nil
            access?.revoke()
            access = nil
        }

        private func run(_ id: UUID, code: String) async {
            func live() -> Bool { attempt == id && current() && scene == .active && !Task.isCancelled }
            guard live(), let grant = access, store.chapterAccess === grant else { return }
            let reader = NearbyTurn.Reader(kind: kind)
            self.reader = reader
            do {
                if fixture {
                    #if DEBUG && targetEnvironment(simulator)
                    try await IOSPreview.connectTurn(reader, code: code)
                    #else
                    throw CancellationError()
                    #endif
                } else {
                    guard !store.isPreview, let token = store.cloudToken else { throw CancellationError() }
                    let binding = try await scope.binding(owner: store.client.fetchCurrentDeviceUserId(token: token))
                    guard live(), store.chapterAccess === grant else { throw CancellationError() }
                    let close = {
                        if attempt == id { stop(selected == nil ? ended : unreadable) }
                    }
                    let viewer = switch kind {
                    case .png: try NearbyHistoryViewer(turnPNGBinding: binding, code: code, onClose: close)
                    case .reply: try NearbyHistoryViewer(turnReplyBinding: binding, code: code, onClose: close)
                    }
                    try await reader.connect(using: viewer.update, onClose: viewer.close)
                }
                while live(), store.chapterAccess === grant {
                    let next = ContinuousClock.now + .seconds(2)
                    while selected == nil && live() && ContinuousClock.now < next {
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    guard live(), store.chapterAccess === grant else { break }
                    if let selected {
                        try await reader.open(selected)
                        self.selected = nil
                    } else {
                        try await reader.refresh()
                    }
                }
            } catch { /* A lost, malformed or expired share always needs a fresh scan. */ }
            if attempt == id { stop(selected == nil ? ended : unreadable) }
        }
    }
}
