// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import SwiftUI
import VaporMacCore
import VaporUI
import VisionKit

/// Enter from one linked host. The code opens a temporary scoped reader without
/// replacing the workspace, changing saved views, or removing place reminders.
struct IOSPairedInput: View {
    let store: IOSPoolStore
    let host: HostSummary
    @State private var open = false

    private var fixture: Bool {
        #if DEBUG && targetEnvironment(simulator)
        return store.isPreview && IOSPreview.isInputFixture && host.hostId == "studio"
        #else
        return false
        #endif
    }

    private func current(_ visit: UUID) -> Bool {
        guard store.accountVisit == visit, store.isSignedIn, store.selectedTab == .hosts,
              !store.state.subscriptionRequired, !store.updateRequired,
              !store.isPreview || fixture, store.macChoices.permits(host.hostId),
              let selected = store.macChoices.host(host.hostId),
              SessionIdentity.same(selected.hostId, host.hostId), SessionIdentity.same(selected.name, host.name)
        else { return false }
        return true
    }

    var body: some View {
        let visit = store.accountVisit
        if current(visit) {
            IOSActionRow(title: "Scan session code", chevron: true) { open = true }
                .accessibilityIdentifier("ios.input.scan." + host.identityKey)
                .accessibilityLabel("Scan session code from " + host.name)
                .fullScreenCover(isPresented: $open) {
                    InputSheet(host: host, fixture: fixture, current: { current(visit) },
                               credential: { store.cloudToken }, close: { open = false })
                }
        }
    }

    /// The live reader publishes a match, never a code. Opening the composer
    /// still requires the separate code, paired view and current action grant.
    struct Invitation: Identifiable {
        let id = UUID()
        let match: SharedChapterInput
        let host: HostSummary
        let current: @MainActor () -> Bool
    }

    struct Inline: View {
        let store: IOSPoolStore
        let invitation: Invitation
        let reading: NearbyReading.Reader
        let current: @MainActor () -> Bool
        @State private var open = false

        var body: some View {
            if invitation.current() {
                if open {
                    InputSheet(host: invitation.host, fixture: store.isPreview, current: current,
                               credential: { store.cloudToken }, close: { reading.discardEdit(); open = false },
                               match: invitation.match, reading: reading, invitation: invitation.id)
                        .frame(maxHeight: 256)
                        .layoutPriority(1)
                } else {
                    let pending = reading.pendingEdit?.invitation == invitation.id
                    Button(pending ? "Scan session code for edit request" : "Scan session code") { open = true }
                        .buttonStyle(.ios(.secondary, fill: true))
                        .accessibilityIdentifier("ios.history.scanInput")
                        .accessibilityHint("Use the separate input code from Continue on iPhone on your Mac.")
                        .padding(.horizontal, IOSMetric.gutter)
                }
            }
        }
    }

    private struct InputSheet: View {
        let host: HostSummary
        let fixture: Bool
        let current: @MainActor () -> Bool
        let credential: @MainActor () -> String?
        let close: () -> Void
        var match: SharedChapterInput?
        var reading: NearbyReading.Reader?
        var invitation: UUID?
        @Environment(\.scenePhase) private var scene
        @State private var session: PairedInputSession?
        @State private var problem: String?
        @State private var scanning = false

        var body: some View {
            VStack(spacing: 0) {
                IOSSheetHeader(title: match == nil ? host.name : "Message this session", cancelTitle: "Close", onCancel: end) { EmptyView() }
                VaporSmoothScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if !current() || session?.stopped == true || session?.editor?.unavailable == true {
                            Text("Session access ended. Check the session on your Mac before sending another message.")
                        } else if let problem {
                            Text(problem)
                        } else if scanning {
                            Text(match == nil ? "Approve this session on your Mac, then tap its code in the viewfinder."
                                             : "Tap the input code for this session in the viewfinder.")
                            IOSTabScanner(scanned: scanned, unavailable: cameraFailed)
                                .frame(height: match == nil ? 300 : 154)
                                .clipShape(RoundedRectangle(cornerRadius: IOSMetric.groupRadius))
                                .accessibilityLabel("Scan the session code on your Mac")
                        } else if let session, let name = session.name, let editor = session.editor, scene == .active {
                            if match == nil && !editor.paused {
                                Text(verbatim: name).font(IOSType.title).accessibilityAddTraits(.isHeader)
                                if let project = session.project { Text(verbatim: project).foregroundStyle(VaporTheme.inkMuted) }
                            }
                            InputControls(editor: editor, fixture: fixture, compact: match != nil, reading: reading,
                                          invitation: invitation, current: current)
                        } else { Text("Checking session access…") }
                    }
                    .font(IOSType.reading)
                    .foregroundStyle(VaporTheme.ink)
                    .padding(IOSMetric.gutter)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .background(VaporTheme.panelBg)
            .privacySensitive()
            .onAppear {
                guard current(), session == nil else { return }
                #if DEBUG && targetEnvironment(simulator)
                if fixture {
                    if let code = try? PairedInputSession.syntheticCode(), match?.matches(code) != false {
                        session = try? PairedInputSession.synthetic()
                    }
                    return
                }
                #endif
                scanning = true
                if !DataScannerViewController.isSupported { cameraFailed() }
            }
            // A task for the previous view can start after a scan. Cancelling
            // its observer must never stop the reader for the new code.
            .task(id: session.map(ObjectIdentifier.init)) { [session] in
                guard let session, !Task.isCancelled else { return }
                await session.observe()
            }
            .task(id: session?.editor?.expiresAt) { [session, stamp = session?.editor?.expiresAt] in
                guard let session, let stamp else { return }
                let end = Date(timeIntervalSince1970: TimeInterval(stamp))
                do { try await Task.sleep(for: .seconds(max(0, min(300, end.timeIntervalSinceNow)))) }
                catch { return }
                if !Task.isCancelled { session.stop() }
            }
            .onChange(of: session?.editor?.unavailable) { _, expired in
                if expired == true { session?.stop() }
            }
            .onChange(of: scene) { _, value in
                if value == .background || (!scanning && value != .active) { end() }
            }
            .onChange(of: current()) { _, allowed in if !allowed { end() } }
            .onDisappear { session?.stop() }
        }

        private func scanned(_ code: String) {
            guard scanning, scene == .active, current(), !fixture else { return }
            scanning = false
            do {
                guard match?.matches(code) != false, let token = credential() else { throw CancellationError() }
                session = try PairedInputSession.open(code: code, host: host.hostId,
                                                      deviceCredential: token, current: current)
            } catch {
                problem = match == nil ? "Couldn’t open this session. Use an approved code from the selected Mac."
                    : "Use the current input code for this session. Close and scan again."
            }
        }

        private func cameraFailed() {
            guard scanning else { return }
            scanning = false
            problem = "Check camera access in Settings and use a supported iPhone to scan a code."
        }

        private func end() {
            scanning = false
            session?.stop()
            close()
        }
    }

    private struct InputControls: View {
        @Bindable var editor: PairedInputEditor
        let fixture: Bool
        let compact: Bool
        let reading: NearbyReading.Reader?
        let invitation: UUID?
        let current: @MainActor () -> Bool
        @Environment(\.dynamicTypeSize) private var typeSize
        @Environment(\.scenePhase) private var scene
        @FocusState private var writing: Bool
        @State private var action: Task<Void, Never>?

        var body: some View {
            VStack(alignment: .leading, spacing: 12) {
                if let expiration = editor.expiresAt {
                    let until = Date(timeIntervalSince1970: TimeInterval(expiration))
                    Text("Access ends at \(until.formatted(date: .omitted, time: .standard))")
                        .font(IOSType.caption).foregroundStyle(VaporTheme.inkMuted)
                }
                if editor.paused {
                    Text("Checking session access. Closing this sheet discards your draft.")
                } else if editor.expiresAt != nil {
                    if editor.busy && editor.sending == nil {
                        ProgressView("Checking session").controlSize(.small)
                    }
                    ForEach(editor.items) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                if editor.sending == item.id {
                                    ProgressView("Sending reply").controlSize(.small)
                                } else {
                                    if item.phase == .submitted {
                                        // spec[impl session.live.reply] spec[impl session.live.retry]
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(VaporTheme.ok).accessibilityHidden(true)
                                    } else if item.phase == .queued {
                                        Image(systemName: "clock").accessibilityHidden(true)
                                    } else if item.phase == .unknown {
                                        ProgressView().controlSize(.small).accessibilityHidden(true)
                                    }
                                    Text(item.status)
                                        .accessibilityIdentifier("ios.input.receipt.\(item.timing.rawValue).\(item.phase.rawValue)")
                                }
                            }
                            .modifier(SubmissionTint(receipt: editor.submittedReplyID == item.id ? item.id : nil,
                                                     active: scene == .active && !fixture))
                            if editor.canEdit(item) {
                                Button("Edit message") {
                                    guard scene == .active, editor.editMessage(item) else { return }
                                    writing = true
                                }
                                .accessibilityIdentifier("ios.input.edit")
                                .accessibilityHint("Restore the text without sending it.")
                            }
                            if item.phase == .queued || item.phase == .unknown {
                                Button(item.receiptAction) { run { await editor.check(item) } }
                                    .accessibilityIdentifier("ios.input.check." + item.timing.rawValue)
                                if item.phase == .queued {
                                    Button("Cancel queued message") { run { await editor.check(item, cancel: true) } }
                                        .accessibilityIdentifier("ios.input.cancel")
                                }
                            }
                        }
                    }
                    if editor.changed {
                        Text("The turn changed. Review the available actions again.")
                            .font(IOSType.caption).foregroundStyle(VaporTheme.warn)
                    }
                    if editor.saveFailed {
                        Text("This iPhone couldn’t update the send status. Your message wasn’t sent. Try again.")
                            .font(IOSType.caption).foregroundStyle(VaporTheme.warn)
                    }
                    if !editor.timings.isEmpty || !editor.draft.isEmpty {
                        if let reading, let request = reading.pendingEdit, invitation == request.invitation {
                            Button(editor.draft.isEmpty ? "Insert edit request" : "Clear your draft to insert the edit request") {
                                guard scene == .active, let invitation, current() else { return }
                                reading.insert(request, invitation: invitation, into: editor, current: current)
                            }
                            .disabled(!editor.draft.isEmpty || editor.busy || editor.timings.isEmpty)
                            .accessibilityHint("Load the request for review without sending it.")
                            .accessibilityIdentifier("ios.links.insert")
                        }
                        TextField("Message this session", text: $editor.draft)
                            .font(IOSType.reading).focused($writing).submitLabel(.done)
                            .onSubmit { writing = false }
                            .padding(.horizontal, 10).frame(minHeight: IOSMetric.touch)
                            .contentShape(RoundedRectangle(cornerRadius: IOSMetric.groupRadius))
                            .onTapGesture {
                                if action == nil { writing = true }
                            }
                            .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: IOSMetric.groupRadius))
                            .accessibilityIdentifier("ios.input.text")
                        if !editor.draft.isEmpty, let correction = SessionInputText.correction(for: editor.draft) {
                            Text(correction).font(IOSType.caption).foregroundStyle(VaporTheme.warn)
                        }
                        let actions = compact && !typeSize.isAccessibilitySize
                            ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(spacing: 12))
                        actions {
                            ForEach(editor.timings, id: \.rawValue) { timing in
                                let intent = editor.intent(for: timing)
                                Button(title(timing, compact: compact)) {
                                    guard let intent else { return }
                                    writing = false
                                    let report = fixture ? nil : IOSTelemetry.reporter()
                                    run {
                                        await editor.submit(intent) { phase in report?(.reply(phase)) }
                                    }
                                }
                                .disabled(intent == nil)
                                .accessibilityLabel(title(timing, compact: false))
                                .accessibilityIdentifier("ios.input." + timing.rawValue)
                            }
                        }
                    }
                    if editor.timings.isEmpty && editor.items.isEmpty {
                        Text("Waiting for a turn that supports the approved actions.")
                    }
                } else { Text("Checking available actions…") }
            }
            .buttonStyle(.ios(.secondary, fill: true))
            .disabled(action != nil)
            .task {
                await editor.refresh()
                var elapsed = 0
                while !Task.isCancelled, editor.revalidate() {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    elapsed += 1
                    if elapsed.isMultiple(of: 5), !editor.busy { await editor.refresh() }
                }
            }
            .onDisappear { action?.cancel(); editor.stop() }
        }

        private func run(_ operation: @escaping @MainActor () async -> Void) {
            guard action == nil, !editor.busy else { return }
            action = Task { await operation(); action = nil }
        }

        private func title(_ timing: PairedInputEditor.Timing, compact: Bool) -> String {
            switch timing {
            case .queue: compact ? "Queue" : "Queue for the next turn"
            case .reply: "Send reply"
            case .steer: compact ? "Steer now" : "Steer this turn"
            }
        }
    }
}
