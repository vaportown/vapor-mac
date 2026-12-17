// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporTabLink
import VaporUI
import VisionKit

/// A turn image has its own code and confirmation. It cannot open history,
/// select a library file or authorize any action on the Mac.
// spec[impl session.content.relay-opt-in] spec[impl session.live.revocation]
struct IOSTurnImage: View {
    let store: IOSPoolStore
    let task: TaskRecord
    let scope: SharedChapterScope
    let visit: UUID
    @State private var presented = false

    private var fixture: Bool {
        #if DEBUG && targetEnvironment(simulator)
        return store.isPreview && IOSPreview.isTurnImageFixture
        #else
        return false
        #endif
    }

    private var current: Bool {
        guard !store.isPreview || fixture, store.accountVisit == visit, store.isSignedIn,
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
            Button("Scan turn image") { if current { presented = true } }
                .buttonStyle(.ios(.secondary, fill: true))
                .accessibilityIdentifier("ios.turnImage.scan")
                .accessibilityHint("Scan an image code from this session on your Mac.")
                .fullScreenCover(isPresented: $presented) {
                    Sheet(store: store, scope: scope, fixture: fixture, current: { current }, dismiss: { presented = false })
                }
                .id(IOSPairedQuestion.Identity(task, visit: visit))
        }
    }

    private struct Sheet: View {
        let store: IOSPoolStore
        let scope: SharedChapterScope
        let fixture: Bool
        let current: @MainActor () -> Bool
        let dismiss: () -> Void
        @Environment(\.scenePhase) private var scene
        @Environment(\.verticalSizeClass) private var vertical
        @State private var scanner = UUID()
        @State private var attempt: UUID?
        @State private var code: String?
        @State private var access: SharedChapterAccess?
        @State private var reader: NearbyTurnImage.Reader?
        @State private var selected: NearbyTurnImage.Reader.Preview?
        @State private var problem: String?
        @State private var finished = false

        private var scanning: Bool { !finished && attempt == nil && problem == nil }
        private let ended = "Image sharing ended. Share the image again on your Mac to get a new code."
        private let unreadable = "This PNG couldn’t be opened. Share the image again on your Mac."

        var body: some View {
            VStack(spacing: 0) {
                IOSSheetHeader(title: "Turn image", cancelTitle: "Close", onCancel: { stop(); dismiss() }) { EmptyView() }
                VaporSmoothScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if !current() {
                            Text("This session is unavailable. Check your Mac and reopen the session.")
                        } else if let problem {
                            Text(problem).accessibilityIdentifier("ios.turnImage.problem")
                            Button("Scan a new image code") {
                                guard scene == .active, current() else { return }
                                scanner = UUID()
                                self.problem = nil
                            }
                            .buttonStyle(.ios(.secondary, fill: true))
                            .accessibilityIdentifier("ios.turnImage.retry")
                        } else if scanning {
                            scan
                        } else if let reader, let preview = reader.preview, scene == .active {
                            content(reader, preview: preview)
                        } else {
                            Text("Checking image access…")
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
            Text("On your Mac, share one image from this turn. Tap its code in the viewfinder. Use the same vapor.town sign-in and Wi-Fi on both devices.")
                .accessibilityIdentifier("ios.turnImage.instructions")
            #if DEBUG && targetEnvironment(simulator)
            if fixture {
                Button("Use test image code") { scanned("sample", scanner: scanner) }
                    .buttonStyle(.ios(.secondary, fill: true))
                    .accessibilityIdentifier("ios.turnImage.sample")
                Button("Use damaged image") { scanned("damaged", scanner: scanner) }
                    .buttonStyle(.ios(.secondary, fill: true))
                    .accessibilityIdentifier("ios.turnImage.damaged")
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
                    .accessibilityLabel("Scan the image code on your Mac")
            } else {
                Text(failure)
            }
        }

        // spec[impl summary.media.context] spec[impl session.attachment.verified]
        @ViewBuilder private func content(_ reader: NearbyTurnImage.Reader, preview: NearbyTurnImage.Reader.Preview) -> some View {
            let layout = vertical == .compact
                ? AnyLayout(HStackLayout(alignment: .top, spacing: 18))
                : AnyLayout(VStackLayout(alignment: .leading, spacing: 14))
            layout {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: preview.label).font(IOSType.title).accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("ios.turnImage.label")
                    VaporMarkdown(preview.summary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let image = reader.image {
                    Image(image, scale: 1, label: Text(verbatim: preview.label))
                        .resizable().scaledToFit()
                        .frame(maxWidth: .infinity)
                        .accessibilityIdentifier("ios.turnImage.image")
                } else if selected != nil {
                    Text("Opening image…")
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Open this image from your Mac? Closing this view ends sharing.")
                            .foregroundStyle(VaporTheme.inkMuted)
                        Button("Open image") {
                            guard scene == .active, current(), selected == nil, self.reader === reader,
                                  reader.preview == preview else { return }
                            selected = preview
                        }
                        .buttonStyle(.ios(.primary, fill: true))
                        .accessibilityIdentifier("ios.turnImage.confirm")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            #if DEBUG && targetEnvironment(simulator)
            if fixture {
                Button("Stop test share") { access?.revoke() }
                    .buttonStyle(.ios(.secondary, fill: true))
                    .accessibilityIdentifier("ios.turnImage.withdraw")
            }
            #endif
        }

        private func scanned(_ value: String, scanner: UUID) {
            guard scanning, self.scanner == scanner, scene == .active, current() else { return }
            guard value.utf8.count <= 128 else { stop(ended); return }
            code = value
            attempt = UUID()
        }

        private func stop(_ reason: String? = nil) {
            if reason == nil { finished = true }
            attempt = nil
            code = nil
            selected = nil
            problem = reason
            reader?.close()
            reader = nil
            access?.revoke()
            access = nil
        }

        private func run(_ id: UUID, code: String) async {
            func live() -> Bool { attempt == id && current() && scene == .active && !Task.isCancelled }
            guard live() else { return }
            store.chapterAccess?.revoke()
            let grant = SharedChapterAccess(scope: scope) { if attempt == id { stop(ended) } }
            let reader = NearbyTurnImage.Reader()
            access = grant
            store.chapterAccess = grant
            self.reader = reader
            do {
                if fixture {
                    #if DEBUG && targetEnvironment(simulator)
                    try await IOSPreview.connectImage(reader, code: code)
                    #else
                    throw CancellationError()
                    #endif
                } else {
                    guard !store.isPreview, let token = store.cloudToken else { throw CancellationError() }
                    let binding = try await scope.binding(owner: store.client.fetchCurrentDeviceUserId(token: token))
                    guard live(), store.chapterAccess === grant else { throw CancellationError() }
                    let viewer = try NearbyHistoryViewer(turnPNGBinding: binding, code: code, onClose: {
                        if attempt == id { stop(selected == nil ? ended : unreadable) }
                    })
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
