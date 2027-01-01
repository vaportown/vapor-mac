// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import SwiftUI
import VaporMacCore
import VaporTabLink
import VaporUI
import VisionKit

/// Review built-in tab names and positions before copying them to this iPhone.
// spec[impl field.agent.tabs+2] spec[impl session.live.revocation]
struct IOSSessionTabs: View {
    let store: IOSPoolStore
    let task: TaskRecord
    let scope: SharedChapterScope
    let subject: FieldSubject
    let visit: UUID
    let current: @MainActor () -> Bool
    let destination: NearbyPanelReview.Destination
    @State private var tabs: NearbyPanelReview.Destination?
    @Environment(\.phoneApps) private var library

    private var sample: Bool {
        #if DEBUG && targetEnvironment(simulator)
        store.isPreview && library != nil && library === IOSPreview.sessionLibrary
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
              PairedQuestionSession(task) == PairedQuestionSession(row),
              FieldSubject(row, mode: store.client.mode, hosts: store.state.hosts) == subject,
              subject.permits(store.client.mode, projects: store.state.projects) else { return false }
        return true
    }

    var body: some View {
        if eligible {
            Button("Scan tabs") { if eligible { tabs = destination } }
                .buttonStyle(.ios(.secondary, fill: true))
                .accessibilityIdentifier("ios.layout.scan")
                .fullScreenCover(item: $tabs) { captured in
                    Sheet(store: store, scope: scope, subject: subject, sample: sample,
                          destination: captured, current: { eligible && captured.current() },
                          dismiss: { tabs = nil })
                }
        }
    }

    private struct Sheet: View {
        let store: IOSPoolStore
        let scope: SharedChapterScope
        let subject: FieldSubject
        let sample: Bool
        let destination: NearbyPanelReview.Destination
        let current: @MainActor () -> Bool
        let dismiss: () -> Void
        @Environment(\.scenePhase) private var scene
        @State private var scanner = UUID()
        @State private var code: String?
        @State private var visit: UUID?
        @State private var access: SharedChapterAccess?
        @State private var viewer: NearbyHistoryViewer?
        @State private var layoutReader: NearbyPanelReview.Reader?
        @State private var problem: String?
        @State private var finished = false
        #if DEBUG && targetEnvironment(simulator)
        @State private var withdrawn = false
        #endif

        private var scanning: Bool { !finished && visit == nil && problem == nil }
        private let ended = "These tabs changed or sharing ended. Your tabs are unchanged. Ask your Mac for a new tab code."
        private let camera = "Check camera access in Settings and use an iPhone that supports scanning."

        var body: some View {
            VStack(spacing: 0) {
                IOSSheetHeader(title: "Session tabs", cancelTitle: "Close",
                               onCancel: { stop(); dismiss() }) { EmptyView() }
                VaporSmoothScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if let problem {
                            Text(problem).accessibilityIdentifier("ios.layout.problem")
                            Button("Scan a new code") {
                                guard current(), scene == .active else { return }
                                scanner = UUID()
                                self.problem = nil
                            }
                            .buttonStyle(.ios(.secondary, fill: true))
                            .accessibilityIdentifier("ios.layout.retry")
                        } else if scanning {
                            scan
                        } else if let layoutReader, current(), scene == .active {
                            reviewTabs(layoutReader)
                        } else {
                            Text("Checking the tabs…")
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
            Text("On your Mac, open New tab in this session. Choose Share tabs with iPhone and check the names. Use the same Vapor login and Wi-Fi. Tap the code here to end other nearby sharing and review these tabs.")
            #if DEBUG && targetEnvironment(simulator)
            if sample {
                Button("Use test code") {
                    guard current(), scene == .active, scanning else { return }
                    withdrawn = false
                    code = "sample"
                    visit = UUID()
                }
                .buttonStyle(.ios(.secondary, fill: true))
                .accessibilityIdentifier("ios.layout.sample")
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
                    .accessibilityLabel("Scan the tab code on your Mac")
            } else { Text(camera) }
        }

        @ViewBuilder private func reviewTabs(_ reader: NearbyPanelReview.Reader) -> some View {
            Text("Only tab names, order, pins, and selection will be copied. No files, app data, or web pages are shared.")
                .accessibilityIdentifier("ios.layout.scope")
            if destination.replacing > 0 {
                Text("This replaces previously shared tabs. Tabs you added or edited on this iPhone stay in place.")
            }
            NearbyPanelContents(reader.layout)
            if !reader.fits {
                Text("Close some tabs on this iPhone first. You can have up to 32 tabs.")
            } else if reader.layout.tabs.isEmpty && destination.replacing == 0 {
                Text("There are no shared tabs to change.")
            } else {
                Button(reader.checking ? "Checking…" : reader.layout.tabs.isEmpty ? "Remove shared tabs" : "Use these tabs") {
                    guard current(), scene == .active else { return }
                    reader.accept()
                }
                .buttonStyle(.ios(.primary, fill: true))
                .disabled(!reader.canAccept)
                .accessibilityIdentifier("ios.layout.use")
                #if DEBUG && targetEnvironment(simulator)
                if sample {
                    Button("Change tabs on Mac") { withdrawn = true }
                        .buttonStyle(.ios(.secondary, fill: true))
                        .accessibilityIdentifier("ios.layout.change")
                        .accessibilityValue(Text(withdrawn ? "Changed on Mac" : "Under review"))
                }
                #endif
            }
        }

        private func stop(_ reason: String? = nil) {
            if reason == nil { finished = true }
            visit = nil
            code = nil
            problem = reason
            layoutReader?.close()
            layoutReader = nil
            viewer?.onClose = nil
            viewer?.close()
            viewer = nil
            access?.revoke()
            access = nil
        }

        private func run(_ id: UUID, code: String) async {
            guard current(), visit == id, scene == .active, !Task.isCancelled else { return }
            if !sample && !code.hasPrefix(NearbyPanelReview.prefix) { stop(ended); return }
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
                    guard code == "sample", store.isPreview, IOSPreview.sessionLibrary != nil else { throw CancellationError() }
                    page = { withdrawn ? IOSPreview.changedTabs : IOSPreview.suggestedTabs }
                    #else
                    throw CancellationError()
                    #endif
                } else {
                    guard !store.isPreview, let token = store.cloudToken else { throw CancellationError() }
                    let owner = try await store.client.fetchCurrentDeviceUserId(token: token)
                    let binding = try NearbyPanelReview.binding(scope, subject: subject, owner: owner)
                    guard live(), SessionIdentity.same(store.cloudToken, token) else { throw CancellationError() }
                    let invite = String(code.dropFirst(NearbyPanelReview.prefix.count))
                    let peer = try NearbyHistoryViewer(tabLayoutBinding: binding, code: invite) {
                        if visit == id { stop(ended) }
                    }
                    viewer = peer
                    page = {
                        if layoutReader?.checking == true {
                            guard live(), SessionIdentity.same(store.cloudToken, token) else { throw CancellationError() }
                            let fresh = try await store.client.fetchCurrentDeviceUserId(token: token)
                            guard SessionIdentity.same(owner, fresh), live() else { throw CancellationError() }
                        }
                        return try await NearbyPanelReview.verifiedPage(token, token: { store.cloudToken }, current: live) {
                            try await peer.update(expand: nil)
                        }
                    }
                }
                let bytes = try await page()
                guard live() else { throw CancellationError() }
                let review = try NearbyPanelReview.Reader(bytes, destination: destination)
                layoutReader = review
                while live() {
                    let next = ContinuousClock.now + .seconds(4)
                    while live() && !review.checking && ContinuousClock.now < next {
                        try await Task.sleep(for: .milliseconds(120))
                    }
                    if try await review.update(current: live, page: page) {
                        stop()
                        dismiss()
                        return
                    }
                }
                throw CancellationError()
            } catch { /* Changed, expired, or withdrawn tabs need a new code. */ }
            if visit == id { stop(ended) }
        }
    }
}
