// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporTabLink
import VaporUI
import VisionKit

/// A phone creates its own app. Nothing in the code grants the Mac access
/// to this library or grants the phone access to the Mac's other tabs.
// spec[impl app.panel.custom] spec[impl session.live.revocation]
struct IOSAppDesign: View {
    let store: IOSPoolStore
    let task: TaskRecord
    let scope: SharedChapterScope
    let subject: FieldSubject
    let visit: UUID
    let current: @MainActor () -> Bool
    let pin: @MainActor (NativeApp) -> Bool
    @State private var presented = false
    @Environment(\.phoneApps) private var library

    private var sample: Bool {
        #if DEBUG && targetEnvironment(simulator)
        store.isPreview && library != nil && library === IOSPreview.designLibrary
        #else
        false
        #endif
    }

    private var eligible: Bool {
        guard current(), store.accountVisit == visit, store.isSignedIn, !store.isPreview || sample,
              store.selectedTab == .tasks, !store.state.subscriptionRequired, !store.updateRequired,
              store.sessionActivity.isCurrent(task), store.macChoices.permitsMissionSession(task.hostId),
              let resolved = scope.resolve(in: store.state),
              let row = store.sessionSelection.inspected(in: store.state.filteredTasks),
              row.hasSameArchiveBinding(as: resolved), SharedChapterScope(row) == scope,
              FieldSubject(row, mode: store.client.mode, hosts: store.state.hosts) == subject,
              subject.permits(store.client.mode, projects: store.state.projects) else { return false }
        return true
    }

    var body: some View {
        if eligible {
            Button("Scan app design") { if eligible { presented = true } }
                .buttonStyle(.ios(.secondary, fill: true))
                .accessibilityIdentifier("ios.design.scan")
                .fullScreenCover(isPresented: $presented) {
                    Sheet(store: store, scope: scope, subject: subject, sample: sample, client: library ?? NativeAppsClient(),
                          current: { eligible },
                          pin: pin, dismiss: { presented = false })
                }
        }
    }

    private struct Sheet: View {
        let store: IOSPoolStore
        let scope: SharedChapterScope
        let subject: FieldSubject
        let sample: Bool
        let client: NativeAppsClient
        let current: @MainActor () -> Bool
        let pin: @MainActor (NativeApp) -> Bool
        let dismiss: () -> Void
        @Environment(\.scenePhase) private var scene
        @State private var scanner = UUID()
        @State private var code: String?
        @State private var visit: UUID?
        @State private var access: SharedChapterAccess?
        @State private var viewer: NearbyHistoryViewer?
        @State private var reader: NearbyAppDesign.Reader?
        @State private var problem: String?
        @State private var finished = false
        #if DEBUG && targetEnvironment(simulator)
        @State private var withdrawn = false
        #endif

        private var scanning: Bool { !finished && visit == nil && problem == nil }
        private let ended = "Sharing ended. Check Apps if you started saving. Ask your Mac for a new code to try again."
        private let camera = "Check camera access in Settings and use an iPhone that supports scanning."

        var body: some View {
            VStack(spacing: 0) {
                IOSSheetHeader(title: "Suggested app", cancelTitle: "Close",
                               onCancel: { stop(); dismiss() }) { EmptyView() }
                VaporSmoothScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if let problem {
                            Text(problem).accessibilityIdentifier("ios.design.problem")
                            Button("Scan a new code") {
                                guard current(), scene == .active else { return }
                                scanner = UUID()
                                self.problem = nil
                            }
                            .buttonStyle(.ios(.secondary, fill: true))
                            .accessibilityIdentifier("ios.design.retry")
                        } else if scanning {
                            scan
                        } else if let reader, current(), scene == .active {
                            review(reader)
                        } else {
                            Text("Checking the suggestion…")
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
            .task(id: visit) { [visit, code] in
                guard let visit, let code, self.visit == visit, !Task.isCancelled else { return }
                self.code = nil
                await run(visit, code: code)
            }
        }

        @ViewBuilder private var scan: some View {
            Text("Use the same Vapor login and Wi-Fi on both devices. On your Mac, open the suggested app in this session and choose Share design with iPhone. Tap the code here to end other nearby session sharing and see the design.")
            #if DEBUG && targetEnvironment(simulator)
            if sample {
                Button("Use test code") {
                    guard current(), scene == .active, scanning else { return }
                    withdrawn = false
                    code = "sample"
                    visit = UUID()
                }
                .buttonStyle(.ios(.secondary, fill: true))
                .accessibilityIdentifier("ios.design.sample")
            } else { cameraView }
            #else
            cameraView
            #endif
        }

        @ViewBuilder private var cameraView: some View {
            if !store.isPreview, DataScannerViewController.isSupported {
                IOSTabScanner(scanned: { [scanner] value in
                    guard scanning, self.scanner == scanner, current(), scene == .active else { return }
                    guard value.utf8.count <= 128 else { stop(ended); return }
                    code = value
                    visit = UUID()
                }, unavailable: { [scanner] in if scanning && self.scanner == scanner { stop(camera) } })
                    .id(scanner)
                    .frame(height: 280)
                    .clipShape(RoundedRectangle(cornerRadius: IOSMetric.groupRadius))
                    .accessibilityLabel("Scan the design code on your Mac")
            } else { Text(camera) }
        }

        @ViewBuilder private func review(_ reader: NearbyAppDesign.Reader) -> some View {
            Text(verbatim: reader.title).font(IOSType.reading.bold()).accessibilityAddTraits(.isHeader)
            Text(verbatim: reader.layout + " · " + reader.fields)
            switch reader.phase {
            case .suggested, .unavailable, .saved:
                if reader.phase == .saved {
                    Text("Saved in Apps. Review again to pin the same copy.")
                } else if reader.phase == .unavailable {
                    Text("Couldn’t confirm this app. Check Apps and review again. If you removed it, ask for a new design.")
                } else {
                    Text("Review checks Apps on this iPhone. It won’t save anything or share your items.")
                }
                Button("Review app") { if current(), scene == .active { reader.review() } }
                    .buttonStyle(.ios(.primary, fill: true))
                    .accessibilityIdentifier("ios.design.review")
            case .checking:
                Text("Checking Apps…")
            case .ready:
                Text("Save a private copy in Apps and pin it for this session visit. Your items stay on this iPhone. Retrying uses the same copy.")
                Button("Create and pin") { if current(), scene == .active { reader.create() } }
                    .buttonStyle(.ios(.primary, fill: true))
                    .accessibilityIdentifier("ios.design.create")
                #if DEBUG && targetEnvironment(simulator)
                if sample {
                    Button("Withdraw on test Mac") { withdrawn = true }
                        .buttonStyle(.ios(.secondary, fill: true))
                        .accessibilityIdentifier("ios.design.withdraw")
                }
                #endif
            case .creating:
                Text("Checking the design and saving…")
            case .closed:
                EmptyView()
            }
        }

        private func stop(_ reason: String? = nil) {
            if reason == nil { finished = true }
            visit = nil
            code = nil
            problem = reason
            reader?.close()
            reader = nil
            viewer?.onClose = nil
            viewer?.close()
            viewer = nil
            access?.revoke()
            access = nil
        }

        private func run(_ id: UUID, code: String) async {
            guard current(), visit == id, scene == .active, !Task.isCancelled else { return }
            store.chapterAccess?.revoke()
            let grant = SharedChapterAccess(scope: scope) { if visit == id { stop(ended) } }
            access = grant
            store.chapterAccess = grant
            func live() -> Bool {
                visit == id && current() && scene == .active && !Task.isCancelled && store.chapterAccess === grant
            }
            do {
                let page: @MainActor () async throws -> Data
                if sample {
                    #if DEBUG && targetEnvironment(simulator)
                    guard code == "sample", client === IOSPreview.designLibrary else { throw CancellationError() }
                    page = {
                        guard !withdrawn else { throw CancellationError() }
                        return IOSPreview.appSuggestion
                    }
                    #else
                    throw CancellationError()
                    #endif
                } else {
                    guard !store.isPreview, let token = store.cloudToken else { throw CancellationError() }
                    let binding = try await NearbyAppDesign.binding(scope, subject: subject,
                                                                   owner: store.client.fetchCurrentDeviceUserId(token: token))
                    guard live() else { throw CancellationError() }
                    let peer = try NearbyHistoryViewer(appDesignBinding: binding, code: code) {
                        if visit == id { stop(ended) }
                    }
                    viewer = peer
                    page = { try await peer.update(expand: nil) }
                }
                let bytes = try await page()
                guard live() else { throw CancellationError() }
                let review = try NearbyAppDesign.Reader(bytes, for: subject, client: client)
                reader = review
                while live() {
                    let next = ContinuousClock.now + .seconds(3)
                    while live() && review.phase != .checking && review.phase != .creating && ContinuousClock.now < next {
                        try await Task.sleep(for: .milliseconds(120))
                    }
                    if try await review.update(current: live, page: page, pin: pin) {
                        stop()
                        dismiss()
                        return
                    }
                }
            } catch { /* Changed, expired or withdrawn designs need a new code. */ }
            if visit == id { stop(ended) }
        }
    }
}
