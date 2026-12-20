// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporTabLink
import VaporUI
import VisionKit

/// A phone can review one app design or a separate layout. Neither
/// invitation grants the other device access to app or document data.
// spec[impl app.panel.custom] spec[impl session.live.revocation]
struct IOSAppDesign: View {
    let store: IOSPoolStore
    let task: TaskRecord
    let scope: SharedChapterScope
    let subject: FieldSubject
    let visit: UUID
    let current: @MainActor () -> Bool
    let pin: @MainActor (NativeApp) -> Bool
    let destination: NearbyPanelReview.Destination
    @State private var presented = false
    @State private var tabs: NearbyPanelReview.Destination?
    @Environment(\.dynamicTypeSize) private var textSize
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
              PairedQuestionSession(task) == PairedQuestionSession(row),
              FieldSubject(row, mode: store.client.mode, hosts: store.state.hosts) == subject,
              subject.permits(store.client.mode, projects: store.state.projects) else { return false }
        return true
    }

    var body: some View {
        if eligible {
            let layout = textSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 6))
            layout {
                if destination.canAddApp {
                    Button("Scan app design") { if eligible { presented = true } }
                        .buttonStyle(.ios(.secondary, fill: true))
                        .accessibilityIdentifier("ios.design.scan")
                        .fullScreenCover(isPresented: $presented) {
                            Sheet(store: store, scope: scope, subject: subject, sample: sample, client: library ?? NativeAppsClient(),
                                  destination: nil, current: { eligible }, pin: pin, dismiss: { presented = false })
                        }
                }
                Button("Scan tabs") { if eligible { tabs = destination } }
                    .buttonStyle(.ios(.secondary, fill: true))
                    .accessibilityIdentifier("ios.layout.scan")
                    .fullScreenCover(item: $tabs) { captured in
                        Sheet(store: store, scope: scope, subject: subject, sample: sample, client: nil,
                              destination: captured, current: { eligible && captured.current() },
                              pin: { _ in false }, dismiss: { tabs = nil })
                    }
            }
        }
    }

    private struct Sheet: View {
        let store: IOSPoolStore
        let scope: SharedChapterScope
        let subject: FieldSubject
        let sample: Bool
        let client: NativeAppsClient?
        let destination: NearbyPanelReview.Destination?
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
        @State private var layoutReader: NearbyPanelReview.Reader?
        @State private var problem: String?
        @State private var finished = false
        #if DEBUG && targetEnvironment(simulator)
        @State private var withdrawn = false
        #endif

        private var scanning: Bool { !finished && visit == nil && problem == nil }
        private var ended: String {
            destination == nil
                ? "Sharing ended. Check Apps if you started saving. Ask your Mac for a new code to try again."
                : "These tabs changed or sharing ended. Your tabs are unchanged. Ask your Mac for a new tab code."
        }
        private let camera = "Check camera access in Settings and use an iPhone that supports scanning."

        var body: some View {
            VStack(spacing: 0) {
                IOSSheetHeader(title: destination == nil ? "Suggested app" : "Session tabs", cancelTitle: "Close",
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
                        } else if let layoutReader, let destination, current(), scene == .active {
                            reviewTabs(layoutReader, destination)
                        } else if let reader, current(), scene == .active {
                            review(reader)
                        } else {
                            Text(destination == nil ? "Checking the suggestion…" : "Checking the tabs…")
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
            if destination != nil {
                Text("On your Mac, open New tab in this session. Choose Share tabs with iPhone and check the names. Use the same Vapor login and Wi-Fi. Tap the code here to end other nearby sharing and review these tabs.")
            } else {
                Text("Use the same Vapor login and Wi-Fi on both devices. On your Mac, open the suggested app in this session and choose Share design with iPhone. Tap the code here to end other nearby session sharing and see the design.")
            }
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
                    .accessibilityLabel(destination == nil ? "Scan the design code on your Mac" : "Scan the tab code on your Mac")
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

        @ViewBuilder private func reviewTabs(_ reader: NearbyPanelReview.Reader, _ destination: NearbyPanelReview.Destination) -> some View {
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
            reader?.close()
            reader = nil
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
            if destination != nil && !sample && !code.hasPrefix(NearbyPanelReview.prefix) { stop(ended); return }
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
                    guard code == "sample", store.isPreview, IOSPreview.designLibrary != nil else { throw CancellationError() }
                    if destination != nil {
                        page = { withdrawn ? IOSPreview.changedTabs : IOSPreview.suggestedTabs }
                    } else {
                        guard client === IOSPreview.designLibrary else { throw CancellationError() }
                        page = {
                            guard !withdrawn else { throw CancellationError() }
                            return IOSPreview.appSuggestion
                        }
                    }
                    #else
                    throw CancellationError()
                    #endif
                } else {
                    guard !store.isPreview, let token = store.cloudToken else { throw CancellationError() }
                    let owner = try await store.client.fetchCurrentDeviceUserId(token: token)
                    let binding = try destination == nil
                        ? NearbyAppDesign.binding(scope, subject: subject, owner: owner)
                        : NearbyPanelReview.binding(scope, subject: subject, owner: owner)
                    guard live(), SessionIdentity.same(store.cloudToken, token) else { throw CancellationError() }
                    let invite = destination == nil ? code : String(code.dropFirst(NearbyPanelReview.prefix.count))
                    let peer = try NearbyHistoryViewer(appDesignBinding: binding, code: invite) {
                        if visit == id { stop(ended) }
                    }
                    viewer = peer
                    page = {
                        if layoutReader?.checking == true {
                            guard live(), SessionIdentity.same(store.cloudToken, token) else { throw CancellationError() }
                            let fresh = try await store.client.fetchCurrentDeviceUserId(token: token)
                            guard SessionIdentity.same(owner, fresh), live() else { throw CancellationError() }
                        }
                        return try await NearbyAppDesign.verifiedPage(token, token: { store.cloudToken }, current: live) {
                            try await peer.update(expand: nil)
                        }
                    }
                }
                let bytes = try await page()
                guard live() else { throw CancellationError() }
                if let destination {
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
                }
                guard let client else { throw CancellationError() }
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
