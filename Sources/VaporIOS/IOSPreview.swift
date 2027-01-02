// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

#if DEBUG
import CryptoKit
import Foundation
import SwiftUI
import UIKit
import UserNotifications
import VaporMacCore
import VaporUI

enum IOSPreviewScenario: String, CaseIterable {
    case onboarding
    case tasks
    case noMacs = "no-macs"
    case offlineMac = "offline-mac"
    case emptySessions = "empty-sessions"
    case emptyPool = "empty-pool"
    case appsEmpty = "apps-empty"
    case appsItems = "apps-items"
    case appsDesign = "apps-design"
    case appsShare = "apps-share"
    #if targetEnvironment(simulator)
    case sessionAlert = "session-alert"
    case browserTab = "browser-tab"
    #endif
    case sessionRowActions = "session-row-actions"
    case compactPrompt = "compact-prompt"
    case sessionArchive = "session-archive"
    case missionDetail = "mission-detail"
    case missionRecovery = "mission-recovery"
    case missionPoolUpdate = "mission-pool-update"
    case missionAnswerReceived = "mission-answer-received"
    case missionPassFuel = "mission-pass-fuel"
    case missionBrief = "mission-brief"
    case missionSchedule = "mission-schedule"
    case missionScheduleReview = "mission-schedule-review"
    case missionQuestion = "mission-question"
    case missionChatUnconfirmed = "mission-chat-unconfirmed"
    case missionNextQuestion = "mission-next-question"
    case sessionDetail = "session-detail"
    case terminalDetail = "terminal-detail"
    case voiceComposer = "voice-composer"
    case transcriptDocument = "transcript-document"
    case composerKeyboard = "composer-keyboard"
    case pool
    case forumInlinePanel = "forum-inline-panel"
    case forumDocuments = "forum-documents"
    case forumWorkflow = "forum-workflow"
    case offlineForumPrepare = "offline-forum-prepare"
    case offlineForumEdit = "offline-forum-edit"
    case offlineForumReopened = "offline-forum-reopened"
    case subscriptionExpired = "subscription-expired"
    case accessRetry = "access-retry"
    case savedMacs = "saved-macs"
    case authExpired = "auth-expired"
    case deviceApproval = "device-approval"

    #if targetEnvironment(simulator)
    static var promptBurst: String? {
        guard draftTestID != nil else { return nil }
        let mode = ProcessInfo.processInfo.environment["VAPOR_IOS_COMPACT_BURST"]
        if current == .compactPrompt, mode == "1" { return "Plan\nNext" }
        if current == .sessionRowActions, mode == "regular" { return "Review the meeting\nKeep the draft" }
        return nil
    }
    #endif

    static var draftTestID: UUID? {
        ProcessInfo.processInfo.environment["VAPOR_IOS_DRAFT_TEST_ID"].flatMap(UUID.init(uuidString:))
    }

    // The same isolated inbox survives a relaunch. Even an empty draft can
    // have saved state after cancellation, so it cannot identify the sender.
    enum SharePhase: String { case source = "1", review }
    static var sharePhase: SharePhase? {
        ProcessInfo.processInfo.environment["VAPOR_IOS_SAMPLE_SHARE"].flatMap(SharePhase.init(rawValue:))
    }
    static var shareTestID: UUID? { sharePhase == nil ? nil : draftTestID }

    static var current: IOSPreviewScenario? {
        ProcessInfo.processInfo.environment["VAPOR_IOS_PREVIEW_SCENARIO"].flatMap(Self.init(rawValue:))
    }

    var missionScene: MissionJourneyView.Scene? {
        switch self {
        case .missionDetail: .detail
        case .missionRecovery: .recovery
        case .missionPoolUpdate: .poolUpdate
        case .missionAnswerReceived: .answerReceived
        case .missionPassFuel: .passFuel
        case .missionBrief: .longBrief
        case .missionSchedule: .schedule
        case .missionScheduleReview: .phoneSchedule
        case .missionQuestion: .phoneQuestion
        case .missionChatUnconfirmed: .phoneUnconfirmed
        case .missionNextQuestion: .phoneNextQuestion
        default: nil
        }
    }
}

/// Both entry points use the shipping Apps view with isolated fixture data.
struct IOSAppsPreview: View {
    let store: IOSPoolStore
    let close: () -> Void
    @State private var journey: AppsJourney?
    @State private var shelf: NativeAppsModel?

    init(store: IOSPoolStore, close: @escaping () -> Void) {
        self.store = store
        self.close = close
    }

    var body: some View {
        if let shelf {
            NativeAppsPage(model: shelf, close: close)
        } else if let journey {
            NativeAppsPage(model: journey.model, close: close)
                .task {
                    guard let scenario = IOSPreviewScenario.current,
                          let scene = AppsJourney.Scene(rawValue: scenario.rawValue) else { return }
                    // Let the page finish its first layout before the runner captures the phone.
                    try? await Task.sleep(for: .milliseconds(400))
                    guard !Task.isCancelled else { return }
                    IOSPreview.writeCheckpoint(store, appsReady: journey.matches(scene))
                }
        } else {
            Color.clear.task {
                do {
                    guard let scenario = IOSPreviewScenario.current else { return }
                    #if targetEnvironment(simulator)
                    if scenario == .forumInlinePanel {
                        shelf = NativeAppsModel(client: AppsShelfJourney())
                        return
                    }
                    #endif
                    let scene = AppsJourney.Scene(rawValue: scenario.rawValue) ?? .empty
                    let preview = try AppsJourney()
                    await preview.prepare(scene)
                    try preview.close()
                    guard preview.matches(scene) else {
                        IOSPreview.writeCheckpoint(store, appsReady: false)
                        return
                    }
                    journey = preview
                } catch {
                    IOSPreview.writeCheckpoint(store, appsReady: false)
                }
            }
        }
    }
}

/// Real-view visual fixtures. Release builds do not contain this launcher or its fixture data.
@MainActor
enum IOSPreview {
    #if targetEnvironment(simulator)
    // Control UIKit's two asynchronous transitions without changing the
    // device's input language, starting a recording or touching a real draft.
    private final class AccessoryProbe: IOSPromptEditor.PromptTextView {
        var simulatesFirstResponder = false
        var simulatedMarkedRange: UITextRange?
        override var isFirstResponder: Bool { simulatesFirstResponder }
        override var markedTextRange: UITextRange? { simulatedMarkedRange }
    }

    private final class SentOffers {
        var keys: [IOSPromptOffer.Key] = []
    }

    private static let sampleAccount = UUID()
    private static let sampleVisit = UUID()
    private static func sampleTarget(ultra: Bool = false) -> CompanionSendTarget {
        CompanionSendTarget(account: sampleAccount, visit: sampleVisit, host: "studio", project: "Sample",
                            model: .init(ultra: ultra), hosts: [], projects: [], hasContext: false)
    }

    // spec[verify ui.focus.prompt]
    private static let protectsComposition: Bool = {
        let draft = CurrentPromptDraft()
        draft.edit(text: "東京")
        var sends = 0
        var presses = [Bool]()
        let parent = IOSPromptEditor(
            selection: .init(), font: .preferredFont(forTextStyle: .body), draft: draft,
            requestFocus: .constant(false), dismissOverlay: { false }, didLeaveEditor: {},
            offer: IOSPromptOffer(draft: draft, sharing: false, target: sampleTarget(),
                                  destinationLabel: "Studio", disabledReason: nil), voiceAvailable: true,
            onVoice: { presses.append($0) }, onDispatch: { _ in sends += 1 }
        )
        let handler = parent.makeCoordinator()
        let view = AccessoryProbe(frame: .zero, textContainer: nil)
        view.text = draft.body.text
        view.delegate = handler
        handler.editor = view
        let toolbar = handler.accessory()
        guard handler.dispatch.isDescendant(of: toolbar), handler.voice.isDescendant(of: toolbar) else { return false }

        @MainActor func tap() {
            handler.dispatch.sendActions(for: .touchUpInside)
            handler.voice.sendActions(for: .touchDown)
            handler.voice.sendActions(for: .touchUpInside)
        }
        view.simulatesFirstResponder = true
        guard let range = view.textRange(from: view.beginningOfDocument, to: view.endOfDocument),
              !range.isEmpty else { return false }
        view.simulatedMarkedRange = range
        tap()
        view.simulatedMarkedRange = nil
        draft.compositionChanged(handler.composition, active: true)
        tap()
        draft.compositionChanged(handler.composition, active: false)
        view.simulatesFirstResponder = false
        tap()
        view.simulatesFirstResponder = true
        view.delegate = nil
        tap()
        view.text = "Earlier draft"
        view.delegate = handler
        handler.dispatch.sendActions(for: .touchUpInside)
        view.delegate = nil
        view.text = draft.body.text
        view.delegate = handler
        guard sends == 0, presses.isEmpty else { return false }
        tap()
        handler.voice.sendActions(for: .touchDown)
        view.simulatesFirstResponder = false
        handler.textViewDidEndEditing(view)
        handler.voice.sendActions(for: .touchCancel)
        handler.dispatch.sendActions(for: .touchUpInside)
        return sends == 1 && presses == [true, false, true, false] && draft.body.text == "東京"
    }()

    // Simulate an edit and a stale tap in the same actor turn. Neither
    // UIKit nor the header has had an opportunity to replace Review yet.
    // spec[verify compose.send.observed-revision]
    private static let protectsRepeat: Bool = {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let draft = CurrentPromptDraft(file: file)
        draft.setDestination(host: "studio", project: "Sample")
        draft.edit(text: "Ready")
        let target = sampleTarget()
        let first = IOSPromptOffer(draft: draft, sharing: false, target: target,
                                   destinationLabel: "Studio", disabledReason: nil)
        guard draft.prepareLaunch(revision: draft.revision, confirmedRepeat: false),
              !first.accepts(draft, sharing: false, target: target) else { return false }
        let sent = SentOffers()
        @MainActor func render(ultra: Bool = false) -> IOSPromptEditor {
            IOSPromptEditor(
                selection: .init(), font: .preferredFont(forTextStyle: .body), draft: draft,
                requestFocus: .constant(false), dismissOverlay: { false }, didLeaveEditor: {},
                offer: IOSPromptOffer(draft: draft, sharing: false, target: sampleTarget(ultra: ultra),
                                      destinationLabel: ultra ? "Studio, Ultra" : "Studio", disabledReason: nil),
                voiceAvailable: false,
                onVoice: { _ in }, onDispatch: { sent.keys.append($0.key) }
            )
        }
        let review = render()
        let handler = review.makeCoordinator()
        let view = AccessoryProbe(frame: .zero, textContainer: nil)
        view.text = draft.body.text
        view.delegate = handler
        handler.editor = view
        view.simulatesFirstResponder = true
        view.inputAccessoryView = handler.accessory()
        let end = NSRange(location: view.textStorage.length, length: 0)
        guard review.offer.label.action == .review, review.offer.accepts(draft, sharing: false, target: target),
              handler.textView(view, shouldChangeTextIn: end, replacementText: "!") else { return false }
        view.textStorage.replaceCharacters(in: end, with: "!")
        handler.textViewDidChange(view)
        handler.dispatch.sendActions(for: .touchUpInside)
        guard draft.flush(), sent.keys.isEmpty, !draft.launchUnconfirmed, draft.body.text == "Ready!",
              !review.offer.accepts(draft, sharing: false, target: target) else { return false }
        handler.parent = render()
        handler.syncDispatch()
        handler.dispatch.sendActions(for: .touchUpInside)
        let seen = handler.parent.offer
        let command = handler.sendCommandID
        guard sent.keys == [seen.key], seen.label.action == .send, seen.accepts(draft, sharing: false, target: target),
              !seen.accepts(draft, sharing: true, target: target) else { return false }
        handler.parent = render()
        handler.syncDispatch()
        guard command == handler.sendCommandID,
              let cached = view.keyCommands?.first(where: { $0.input == "\r" && $0.modifierFlags == .command }),
              let action = cached.action else { return false }
        handler.parent = render(ultra: true)
        handler.syncDispatch()
        // Deliver the old command through the same responder. A fresh
        // Command-Return still works even though both actions say Send.
        guard UIApplication.shared.sendAction(action, to: view, from: cached, for: nil), sent.keys == [seen.key],
              view.invokeCommand(input: "\r", modifiers: .command),
              sent.keys == [seen.key, handler.parent.offer.key] else { return false }
        return !seen.accepts(draft, sharing: false, target: sampleTarget(ultra: true))
            && handler.parent.offer.label.name == seen.label.name && handler.parent.offer.key != seen.key
            && handler.sendCommandID != command && handler.dispatch.accessibilityValue == "Studio, Ultra"
    }()
    #endif

    static weak var focusedEditor: UITextView?
    static var keyboardVisible: Bool {
        #if targetEnvironment(simulator)
        guard protectsComposition, protectsRepeat else { return false }
        #endif
        guard let editor = focusedEditor, editor.isFirstResponder,
              let row = editor.inputAccessoryView as? UIStackView, row.window != nil else { return false }
        let tools = row.arrangedSubviews.compactMap { $0 as? UIButton }
        guard tools.count == 7, editor.isEditable, editor.isSelectable,
              editor.smartDashesType == .no, editor.smartQuotesType == .no, editor.smartInsertDeleteType == .no,
              tools.prefix(6).allSatisfy({ $0.image(for: .normal) != nil }),
              let font = editor.font else { return false }
        if let name = VaporAppearanceModel.shared.readingFontName, let expected = UIFont(name: name, size: font.pointSize),
           font.fontName != expected.fontName { return false }
        let labels = tools.compactMap(\.accessibilityLabel)
        return labels == ["Hide keyboard", "Undo edit", "Redo edit", "Move up one line", "Move down one line", "Hold to dictate", "Send prompt"]
            && tools[5].isEnabled && !tools[6].isEnabled
            && tools[6].title(for: .normal) == VaporAction.send.style.label
            && tools[6].accessibilityHint == "Write a prompt."
    }

    static let now: UInt64 = 1_765_000_600

    private static var laterSessions: [TaskRecord] {
        #if targetEnvironment(simulator)
        if ["session-list", "session-push"].contains(ProcessInfo.processInfo.environment["VAPOR_IOS_ACTIVITY_UPDATES"] ?? "") {
            let rows = (1...SessionGrid.recentPage).map { index in
                task(id: "studio-ready-\(index)", host: "studio", title: "Review build \(index)", state: .idle, headline: "Ready")
            }
            // A single closed session sorts after the first page regardless of ties.
            return rows + [task(id: "studio-closed", host: "studio", title: "Check release", state: .exited, headline: "Finished")]
        }
        #endif
        return []
    }

    static func configure(_ store: IOSPoolStore, scenario: IOSPreviewScenario) {
        store.nowSecs = now
        if scenario == .appsEmpty { return }
        guard scenario != .onboarding && scenario != .deviceApproval else {
            if scenario == .deviceApproval {
                store.isSigningIn = true
                store.deviceAuth = DeviceAuthStartResponse(
                    deviceCode: "fixture-only", userCode: "VAPR-1234",
                    verificationUrl: "https://vapor.town/device?code=VAPR-1234",
                    expiresAtMs: (now + 600) * 1_000, interval: 3
                )
            }
            return
        }
        store.cloudToken = "fixture-only"
        store.billing = CloudBillingStatus(email: "dev@example.test", plan: "pro", active: true, free: true)
        store.state = workspace(scenario)
        if let check = store.notifications.begin(.inspect) {
            _ = store.notifications.checked(check, access: .notDetermined)
        }
        #if targetEnvironment(simulator)
        if forumImage { IOSPreviewNetworkBlocker.prepareForumImage(imageSnapshot) }
        if notificationRecovery {
            store.registeredDevice = RegisteredDevice(id: "preview", platform: "ios", environment: "sandbox")
            if let check = store.notifications.begin(.inspect) {
                _ = store.notifications.checked(check, access: .authorized(alerts: true))
            }
        }
        if scenario == .sessionRowActions, ProcessInfo.processInfo.environment["VAPOR_IOS_ACTIVITY_UPDATES"] == "paused" {
            advanceActivity(&store.state, step: 2)
            advanceActivity(&store.state, step: 3)
        }
        if meetingStorage != nil, ProcessInfo.processInfo.environment["VAPOR_IOS_ACTIVITY_UPDATES"] == "meeting-removed" {
            store.state.tasks.removeAll { $0.hostId == "studio" && $0.id == "studio-build" }
        }
        if isInputFixture { store.navigate(.tab(.hosts)) }
        if isQuestionFixture {
            store.handlePushRoute(PushRoute(hostId: "studio", taskId: "studio-build"))
        }
        if scenario == .sessionRowActions, ProcessInfo.processInfo.environment["VAPOR_IOS_ACTIVITY_UPDATES"] == "session-push" {
            store.handlePushRoute(PushRoute(hostId: "studio", taskId: "studio-closed"))
        }
        #endif
        switch scenario {
        case .noMacs:
            store.state = PoolState(connection: .connected(hasInitialSnapshot: true))
        case .offlineMac:
            store.state.tasks = []
            store.state.selectedHostId = "laptop"
        case .emptySessions:
            store.state.tasks = []
        case .emptyPool:
            store.state.accounts = []
            store.navigate(.tab(.pool))
        case .appsItems, .appsDesign, .appsShare:
            store.state = PoolState(connection: .connected(hasInitialSnapshot: true))
            store.navigate(.tab(.apps))
        case .sessionDetail:
            store.handlePushRoute(PushRoute(hostId: "studio", taskId: "studio-review"))
        case .terminalDetail:
            store.handlePushRoute(PushRoute(hostId: "studio", taskId: "studio-build"))
        case .forumInlinePanel, .forumDocuments, .forumWorkflow, .offlineForumPrepare, .offlineForumEdit, .offlineForumReopened:
            store.state.selectedHostId = nil
            store.navigate(.tab(.forum))
        case .pool:
            store.navigate(.tab(.pool))
        case .accessRetry, .savedMacs:
            store.accountEmail = "dev@example.test"
            // Access retry starts with saved writing from a version that omitted the Mac.
            if scenario == .savedMacs { store.currentDraft.prepareDestination(host: store.state.selectedHostId) }
            store.currentDraft.edit(text: "Review the reconnect test.")
            if scenario == .accessRetry {
                store.billing = nil
                PoolReducer.markSubscriptionRequired(state: &store.state)
            } else {
                store.state.connection = .reconnecting(attempt: 1, nextRetrySecs: 5)
                store.cachedSessionsAt = now - 60
                store.navigate(.tab(.hosts))
            }
        case .subscriptionExpired:
            store.billing = CloudBillingStatus(plan: "free", active: false, subscriptionRequired: true)
            PoolReducer.markSubscriptionRequired(state: &store.state)
        case .authExpired:
            store.signOut()
            store.errorMessage = "Your sign-in expired. Sign in again to reconnect."
        default:
            break
        }
    }

    static func workspace(_ scenario: IOSPreviewScenario) -> PoolState {
        let filterPreview = scenario == .sessionRowActions && ProcessInfo.processInfo.environment["VAPOR_IOS_ACTIVITY_UPDATES"] == "session-filter"
        let question = scenario == .tasks || scenario == .pool || scenario == .sessionDetail || scenario == .accessRetry || filterPreview
        let laptop = scenario == .accessRetry || scenario == .offlineMac ? "Linux PC" : "MacBook"
        let scrolled = scenario == .sessionRowActions && ProcessInfo.processInfo.environment["VAPOR_IOS_ACTIVITY_UPDATES"] == "scrolled"
        let sameTitle = scenario == .sessionRowActions && ProcessInfo.processInfo.environment["VAPOR_IOS_ACTIVITY_UPDATES"] == "session-list"
        return PoolState(
            connection: .connected(hasInitialSnapshot: true),
            accounts: [account(host: "studio"), account(host: "laptop")],
            tasks: [
                task(id: "studio-review", host: "studio", title: sameTitle ? "Review build" : "Review relay changes",
                     state: scenario == .sessionArchive ? .idle : .waiting,
                     headline: "Should I test a reconnect after a timeout?",
                     prompt: scenario == .sessionDetail ? "Check whether reconnecting can send a relay request twice." : nil,
                     question: question, folder: sameTitle ? "/home/dev/services/vapor" : nil),
                task(id: "studio-build", host: "studio", title: sameTitle ? "Review build" : "Build iOS companion", state: .working,
                     headline: "Running commands",
                     prompt: scrolled ? String(repeating: "Compare both test runs and list the changes.\n\n", count: 40) : nil,
                     terminal: scenario == .terminalDetail, folder: sameTitle ? "/home/dev/mobile/vapor" : nil),
                task(id: "laptop-docs", host: "laptop", title: "Update documentation", state: .idle, headline: "Ready"),
            ] + (scenario == .sessionRowActions ? laterSessions : []),
            projects: [
                ProjectInfo(name: "vapor", path: "/home/dev/src/vapor", activeRexSession: true, hostId: "studio"),
                ProjectInfo(name: "vapor-mac", path: "/home/dev/src/vapor-mac", activeRexSession: false, hostId: "laptop"),
            ],
            hosts: [
                HostSummary(hostId: "studio", name: "Mac Studio", online: true, lastSeenSecs: now, projectCount: 1, activeTasks: 2),
                HostSummary(hostId: "laptop", name: laptop, online: false, lastSeenSecs: now - 90, projectCount: 1, activeTasks: 0),
            ],
            selectedHostId: "studio", metadata: ["preview": "synthetic"], lastSnapshotAtSecs: now
        )
    }

    #if targetEnvironment(simulator)
    nonisolated static var mixedGrid: Bool {
        IOSPreviewScenario.current == .sessionRowActions &&
            ProcessInfo.processInfo.environment["VAPOR_IOS_ACTIVITY_UPDATES"] == "mixed-grid"
    }

    static var musicFiles: Bool {
        IOSPreviewScenario.current == .sessionRowActions &&
            ProcessInfo.processInfo.environment["VAPOR_IOS_ACTIVITY_UPDATES"] == "music"
    }

    static let sessionLibrary: NativeAppsClient? = {
        guard IOSPreviewScenario.current == .sessionRowActions, let id = IOSPreviewScenario.draftTestID,
              ProcessInfo.processInfo.environment["VAPOR_IOS_ACTIVITY_UPDATES"] == "session-apps" else { return nil }
        return NativeAppsClient(directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("session-apps-" + id.uuidString, isDirectory: true))
    }()

    /// Mount the session only after the temporary library is ready. Returning
    /// to the session must reuse the same app and its saved items.
    struct SessionApps: ViewModifier {
        let library: NativeAppsClient?
        private enum Phase { case loading, ready, failed }
        @State private var phase = Phase.loading

        func body(content: Content) -> some View {
            if let library {
                switch phase {
                case .loading:
                    Color.clear.task {
                        do {
                            var state = try await library.perform(.list, revision: nil)
                            try Task.checkCancellation()
                            if state.apps.isEmpty {
                                state = try await library.perform(.create(name: "Listening log"), revision: state.revision)
                            }
                            guard !Task.isCancelled else { return }
                            phase = state.apps.map(\.view.name) == ["Listening log"] ? .ready : .failed
                        } catch {
                            if !Task.isCancelled { phase = .failed }
                        }
                    }
                case .ready:
                    content.environment(\.phoneApps, library)
                case .failed:
                    Text("Couldn’t prepare the Listening log fixture.")
                }
            } else {
                content
            }
        }
    }

    static let suggestedTabs = Data(#"{"focus":1,"tabs":[{"app":"files","pinned":true,"title":"Release files"},{"app":"files","pinned":true,"title":"Examples"},{"app":"notes","pinned":false,"title":"Minutes"}],"version":1}"#.utf8)
    static let changedTabs = Data(#"{"focus":0,"tabs":[{"app":"music","pinned":true,"title":"Intro"}],"version":1}"#.utf8)

    nonisolated static var sessionMission: Bool {
        IOSPreviewScenario.current == .sessionRowActions &&
            ProcessInfo.processInfo.environment["VAPOR_IOS_ACTIVITY_UPDATES"] == "kept-session"
    }

    nonisolated static var forumImage: Bool {
        IOSPreviewScenario.current == .sessionRowActions &&
            ProcessInfo.processInfo.environment["VAPOR_IOS_ACTIVITY_UPDATES"] == "forum-image"
    }

    // Let XCTest start one local delivery after it finds the asking session.
    // Keep the current step visible if a system call stalls.
    struct SessionAlertControl: View {
        private enum Phase: String {
            case starting = "Preparing notification"
            case authorizing = "Requesting provisional access"
            case denied = "Notification access denied"
            case ready = "Send test notification"
            case scheduling = "Scheduling session notification"
            case checking = "Waiting for Notification Center"
            case delivered = "Session notification delivered"
            case missing = "Session notification missing"
            case failed = "Notification request failed"
        }

        private let launchID = ProcessInfo.processInfo.environment["VAPOR_IOS_ALERT_LAUNCH"].flatMap(UUID.init(uuidString:))
        @State private var phase = Phase.starting
        @State private var pendingStep = Phase.authorizing.rawValue

        var body: some View {
            Button(phase == .authorizing ? pendingStep : phase.rawValue) {
                guard phase == .ready else { return }
                phase = .scheduling
                Task {
                    do { try await postSessionNotification() }
                    catch { phase = .failed }
                }
            }
            .buttonStyle(.ios(.secondary))
            .disabled(phase != .ready)
            .accessibilityIdentifier("ios.preview.sessionAlert")
            .accessibilityValue(Text(verbatim: launchID?.uuidString ?? ""))
            .task { await prepareAccess() }
            .task(id: phase) { await checkPendingAccess() }
        }

        private func prepareAccess() async {
            guard phase == .starting else { return }
            phase = .authorizing
            let granted = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .provisional])
            guard !Task.isCancelled, phase == .authorizing else { return }
            guard let granted else { phase = .failed; return }
            phase = granted ? .ready : .denied
        }

        // If the first reply is slow, read the system setting once. Neither
        // reply can re-enable Send after the test has used it.
        private func checkPendingAccess() async {
            guard phase == .authorizing else { return }
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            pendingStep = "Reading notification settings"
            let access = await IOSNotificationAccess.read()
            guard !Task.isCancelled, phase == .authorizing else { return }
            switch access {
            case .provisional, .authorized: phase = .ready
            case .denied: phase = .denied
            case .notDetermined: pendingStep = "Waiting for a decision"
            case .ephemeral: pendingStep = "Temporary notification access"
            case .unknown: pendingStep = "Unknown notification setting"
            }
        }

        private func postSessionNotification() async throws {
            let center = UNUserNotificationCenter.current()
            let id = UUID().uuidString
            let content = UNMutableNotificationContent()
            content.interruptionLevel = .passive
            content.title = "Session needs you"
            content.subtitle = "Mac Studio"
            content.userInfo = ["vapor": ["eventType": "task_updated", "hostId": "studio", "taskId": "studio-review", "status": "waiting"]]
            let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
            try await center.add(request)
            phase = .checking
            let deadline = ContinuousClock.now + .seconds(6)
            repeat {
                if await center.deliveredNotifications().contains(where: { $0.request.identifier == id }) {
                    phase = .delivered
                    return
                }
                try await Task.sleep(for: .milliseconds(100))
            } while ContinuousClock.now < deadline
            phase = .missing
        }
    }

    static var illustratedForum: Bool {
        IOSPreviewScenario.current == .forumInlinePanel
            && ProcessInfo.processInfo.environment["VAPOR_IOS_ACTIVITY_UPDATES"] == "forum-sketch"
    }

    static var microphoneRecovery: Bool {
        IOSPreviewScenario.current == .sessionRowActions
            && ProcessInfo.processInfo.environment["VAPOR_IOS_ACTIVITY_UPDATES"] == "microphone-return"
    }

    private(set) static var microphoneAccess = MobileRecording.Access.denied

    /// Change only the simulated system reading, then run the foreground check.
    @ViewBuilder static func microphoneControl(in store: IOSPoolStore) -> some View {
        if store.isPreview, microphoneRecovery {
            let granted = store.microphone.access == .granted
            IOSActionRow(title: granted ? "Simulate turning off the microphone" : "Simulate allowing the microphone") {
                microphoneAccess = granted ? .denied : .granted
                store.handleSceneBecameActive()
            }
            .accessibilityIdentifier(granted ? "ios.preview.disableMicrophone" : "ios.preview.restoreMicrophone")
        }
    }

    private static var notificationRecovery: Bool {
        IOSPreviewScenario.current == .sessionRowActions
            && ProcessInfo.processInfo.environment["VAPOR_IOS_ACTIVITY_UPDATES"] == "notification-return"
    }

    /// Simulate a settings return while an older grant and relay reply are in flight.
    /// The preview has no connection to iOS permissions, APNs, or the relay.
    @ViewBuilder static func notificationControl(in store: IOSPoolStore) -> some View {
        if store.isPreview, notificationRecovery {
            let blocked = store.notifications.access == .denied
            IOSActionRow(title: blocked ? "Simulate restoring access" : "Simulate turning off notifications") {
                if blocked {
                    guard let check = store.notifications.begin(.inspect) else { return }
                    _ = store.notifications.checked(check, access: .authorized(alerts: true))
                } else {
                    guard case .register(let relay, _) = store.notifications.receivedToken("fixture"),
                          let older = store.notifications.begin(.inspect),
                          let current = store.notifications.begin(.inspect) else { return }
                    _ = store.notifications.checked(current, access: .denied)
                    _ = store.notifications.checked(older, access: .authorized(alerts: true))
                    store.notifications.finish(.relay(relay))
                }
            }
            .accessibilityIdentifier(blocked ? "ios.preview.restoreNotifications" : "ios.preview.disableNotifications")
        }
    }

    static var isInputFixture: Bool {
        IOSPreviewScenario.current == .sessionRowActions &&
            ProcessInfo.processInfo.environment["VAPOR_IOS_ACTIVITY_UPDATES"] == "paired-input"
    }

    /// Use an isolated encrypted store, the real draft and Notes reader. The
    /// simulator supplies speech and a lost handoff without opening a mic.
    static let meetingStorage: DeviceMeetingNotes? = {
        guard IOSPreviewScenario.current == .sessionRowActions, let id = IOSPreviewScenario.draftTestID,
              let stage = ProcessInfo.processInfo.environment["VAPOR_IOS_ACTIVITY_UPDATES"],
              stage == "meeting-note" || stage == "meeting-removed" else { return nil }
        return DeviceMeetingNotes(root: FileManager.default.temporaryDirectory
            .appendingPathComponent("meetings-" + id.uuidString, isDirectory: true))
    }()

    static func meetingControls(_ meeting: MeetingRecording) -> some View {
        MeetingPreview(meeting: meeting)
    }

    private struct MeetingPreview: View {
        let meeting: MeetingRecording
        @State private var end = Date.distantPast

        var body: some View {
            let start = Date(timeIntervalSince1970: TimeInterval(IOSPreview.now) - 4050)
            MeetingControls(meeting: meeting, busy: meeting.active, recording: meeting.active, start: {
                let opening = "Pat opened the call."
                if !meeting.hasWords {
                    end = start.addingTimeInterval(900)
                    meeting.begin(start)
                    meeting.receive(opening, at: end)
                } else if meeting.draft.body.text == opening {
                    end = start.addingTimeInterval(1800)
                    meeting.begin(start.addingTimeInterval(900))
                    meeting.receive("Ana reviewed the build.", at: end)
                    // The simulator terminates while recording, before any stop callback.
                    meeting.draft.flush()
                } else {
                    // The five minutes between recordings should not count toward duration.
                    end = start.addingTimeInterval(4050)
                    meeting.begin(start.addingTimeInterval(2100))
                    meeting.receive("Jae closed the call.", at: end)
                }
            }, stop: {
                meeting.finish(end)
            })
        }
    }

    static func interruptMeetingSave(_ storage: DeviceMeetingNotes, note: MeetingNote, mode: RelayConnectionMode) async throws {
        guard storage === meetingStorage else { throw CancellationError() }
        guard try await storage.list(note.subject, mode: mode).count == 1 else { return }
        let newer = MeetingNote(subject: note.subject, id: UUID(), title: "Later meeting",
                                transcript: "A different meeting.", source: .ios, timing: nil)
        try await storage.save(newer, mode: mode)
        throw MeetingNoteSource.Failure.savedWithoutTab
    }

    static var isPermissionFixture: Bool {
        IOSPreviewScenario.current == .sessionRowActions &&
            ProcessInfo.processInfo.environment["VAPOR_IOS_ACTIVITY_UPDATES"] == "paired-permission"
    }

    static var isQuestionFixture: Bool {
        isPermissionFixture || (IOSPreviewScenario.current == .sessionRowActions &&
            ProcessInfo.processInfo.environment["VAPOR_IOS_ACTIVITY_UPDATES"] == "paired-question")
    }

    static var questionTestID: UUID? {
        guard isQuestionFixture, !isPermissionFixture,
              let value = ProcessInfo.processInfo.environment["VAPOR_IOS_QUESTION_TEST_ID"] else { return nil }
        return UUID(uuidString: value)
    }

    static var copyOnlyMenu: Bool {
        IOSPreviewScenario.current == .sessionRowActions
            && ProcessInfo.processInfo.environment["VAPOR_IOS_ACTIVITY_UPDATES"] == "copy-only"
    }

    /// Withdraw just the prompt while the current sheet is on screen. The
    /// session, host and wrapper must stay identical across the refresh.
    @ViewBuilder static func menuRefreshControl(in store: IOSPoolStore, target: SessionRowMenuTarget) -> some View {
        if store.isPreview, copyOnlyMenu {
            Button("Next") {
                guard let row = target.record(in: store.state.tasks, mode: store.client.mode),
                      let index = store.state.tasks.firstIndex(of: row), let host = row.hostId else { return }
                store.state.tasks[index] = task(id: row.id, host: host, title: row.title, state: row.state,
                                                headline: row.headline, prompt: "")
            }
            .buttonStyle(IOSButtonStyle(variant: .ghost, minimumTouch: IOSMetric.sheetTouch))
            .accessibilityIdentifier("ios.preview.withdrawPrompt")
        }
    }

    @ViewBuilder static func summaryHistory(for task: TaskRecord, store: IOSPoolStore, input: Binding<IOSPairedInput.Invitation?>, reading: NearbyReading.Reader, files: NearbyFilePreview.Reader) -> some View {
        if IOSPreviewScenario.current == .sessionRowActions, task.hostId == "studio", task.id == "studio-build",
           let mode = ProcessInfo.processInfo.environment["VAPOR_IOS_ACTIVITY_UPDATES"] {
            if mode == "history" { SummaryPreview(store: store, input: input) }
            if mode == "live-history" {
                SummaryPreview(store: store, input: input, step: task.updatedAtSecs > now ? task.updatedAtSecs - now : 0,
                               offerInput: false, files: files, headline: task.headline)
            }
            if mode == "handoff" {
                SummaryPreview(store: store, input: input, step: task.provider == .codex ? 0 : 2, offerInput: false)
            }
            if mode == "reading" {
                ReadingPreview(store: store, input: input, reader: reading,
                               step: task.updatedAtSecs > now ? task.updatedAtSecs - now : 0)
            }
            if mode == "files" { FilePreviewFixture(reader: files) }
            if mode == "folder" || forumImage {
                SharedFilesFixture(reader: files, step: task.updatedAtSecs > now ? task.updatedAtSecs - now : 0)
            }
            if ["turn-image", "turn-reply"].contains(mode), let scope = SharedChapterScope(task) {
                IOSSharedTurn(store: store, task: task, scope: scope, visit: store.accountVisit,
                              kind: mode == "turn-image" ? .png : .reply)
            }
        }
    }

    static func isTurnFixture(_ kind: NearbyTurn.Kind) -> Bool {
        IOSPreviewScenario.current == .sessionRowActions &&
            ProcessInfo.processInfo.environment["VAPOR_IOS_ACTIVITY_UPDATES"] == (kind == .png ? "turn-image" : "turn-reply")
    }

    /// The simulator supplies only a generated page and one reviewed block.
    /// Exercise the typed reader and decoder without opening a live connection.
    static func connectTurn(_ reader: NearbyTurn.Reader, code: String) async throws {
        let image = reader.kind == .png
        guard isTurnFixture(reader.kind), code == "sample" || code == "damaged" || (image && code == "page") else {
            throw CancellationError()
        }
        let bytes = image ? chartPNG() : Data(originalReply.utf8)
        let first = 3 << 30
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        var fields: [String: Any] = [
            "turn": 5, "kind": reader.kind.rawValue,
            "summary": image ? "The chart shows all six build checks." : "The launch fix passed all six checks.",
            "offer": ["first": first, "sha256": hash, "bytes": bytes.count, "format": image ? "image/png" : "text/markdown"]
        ]
        if code == "page" { fields["part"] = NearbyTurn.ImagePart.firstPage.rawValue }
        let page = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
        try await reader.connect(using: { request in
            guard let request else { return page }
            guard request == first else { throw CancellationError() }
            return code == "damaged" ? Data(bytes.dropLast()) : bytes
        }, onClose: {})
    }

    private static let originalReply = """
    ## First launch

    The first build showed an empty frame.

    I opened a fresh session and watched the screen while the Mac prepared its first update. The phone received the title before the first line of activity.

    I repeated the check on a slower connection. The title stayed in place when the next update arrived. The new text briefly appeared below the keyboard, leaving the visible area blank.

    ## Reading position

    The third check caught a scroll jump.

    I changed the reader to keep the selected turn visible while the updates arrived. Then I opened a long reply and scrolled halfway down the screen before switching the network off.

    The last visible paragraph stayed in place. The draft below the conversation kept the same text. I disconnected a second time during a fresh launch to check what someone would see before any content arrived.

    ## Final pass

    The phone displays a short message as it waits for the first update. When the Mac reconnects, activity returns to the same turn. I reopened the session with the keyboard up and repeated the interrupted launch on a narrow screen.

    All six checks passed on the last build.
    """

    private static func chartPNG() -> Data {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 240, height: 104))
        return renderer.pngData { context in
            UIColor.black.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 240, height: 104))
            UIColor.systemOrange.setFill()
            for (i, value) in [30, 50, 38, 65, 59, 82].enumerated() {
                context.fill(CGRect(x: 13 + i * 37, y: 92 - value, width: 26, height: value))
            }
        }
    }

    private static let chart = chartPNG()
    private static let chartDigest = SHA256.hash(data: chart).map { String(format: "%02x", $0) }.joined()
    private static let chartFile = "f_" + String(repeating: "1", count: 26)

    private static var imageSnapshot: Data? {
        let body = """
        ```vapor-image
        {"file":"\(chartFile)","mime":"image/png","bytes":\(chart.count),"sha256":"\(chartDigest)","alt":"Six orange bars compare the build checks."}
        ```
        """
        let thread: [String: Any] = ["id": "checks", "project": "vapor", "title": "Build checks", "status": "open",
                                     "created_by": "Kim", "created_at_secs": 10, "updated_at_secs": 10]
        let post: [String: Any] = ["id": "chart", "thread_id": "checks", "project": "vapor",
                                   "author": "Kim", "body": body, "created_at_secs": 10]
        return try? JSONSerialization.data(withJSONObject: ["threads": [thread], "posts": [post],
                                                           "tasks": [], "questions": [], "decisions": []])
    }

    private struct SharedFilesFixture: View {
        let reader: NearbyFilePreview.Reader
        let step: UInt64
        @State private var publisher = NearbyFilePreview.Publisher()
        @State private var visit = UUID()

        var body: some View {
            Text("Reading summaries").font(IOSType.caption)
                .task(id: step) { [step] in
                    guard !Task.isCancelled else { return }
                    let subject = FieldSubject(kind: .session, id: "studio-build", host: "studio", project: "vapor")
                    if IOSPreview.forumImage {
                        // Share an identical copy, then the referenced file, then withdraw it.
                        guard step < 2 else { publisher.detach(visit); reader.update(nil); return }
                        let file = step == 0 ? "f_" + String(repeating: "2", count: 26) : IOSPreview.chartFile
                        guard let choice = NearbyFilePreview.Selection(file: file, mime: "image/png",
                            bytes: IOSPreview.chart.count, sha256: IOSPreview.chartDigest) else { return }
                        publisher.attach(visit, subject: subject) { _, index in index == nil ? Data() : IOSPreview.chart }
                        let offer = try? await publisher.approve(choice, subject: subject, visit: visit)
                        guard !Task.isCancelled else { return }
                        reader.update(offer)
                        return
                    }
                    if step == 1, let grant = publisher.folder {
                        publisher.withdraw(grant)
                    }
                    // The Mac explicitly approves again before disconnection.
                    // Reconnecting the session alone must never recreate a tab.
                    if step == 0 || step == 2 {
                        _ = try? await NearbyFolder.example(publisher, visit: visit, subject: subject, image: IOSPreview.chartPNG())
                    }
                    let grant = await publisher.confirmedFolder(visit: visit)
                    guard !Task.isCancelled else { return }
                    reader.update(nil, folder: grant)
                }
                .task(id: reader.pending) { [request = reader.pending] in
                    guard let request, !Task.isCancelled, reader.pending == request else { return }
                    let block = await publisher.frame(request.index, visit: visit)
                    guard !Task.isCancelled else { return }
                    try? reader.receive(block, for: request)
                }
                .onDisappear { publisher.detach(visit); reader.update(nil) }
        }
    }

    /// Feed the same block validator and PNG decoder as the nearby session.
    /// Only the simulator owns this synthetic host. Even the damaged PNG
    /// carries a valid digest so the real decoder must handle it.
    private struct FilePreviewFixture: View {
        private enum Sample { case none, text, damaged, replacement }
        let reader: NearbyFilePreview.Reader
        @State private var publisher = NearbyFilePreview.Publisher()
        @State private var visit = UUID()
        @State private var sample: Sample
        private let subject = FieldSubject(kind: .session, id: "studio-build", host: "studio", project: "vapor")

        init(reader: NearbyFilePreview.Reader, startWithText: Bool = true) {
            self.reader = reader
            _sample = State(initialValue: startWithText ? .text : .none)
        }

        var body: some View {
            let label = switch sample {
            case .none: "Share test PNG"
            case .text: "Share damaged PNG"
            case .damaged: "Share replacement PNG"
            case .replacement: "PNG shared"
            }
            Button(label) {
                sample = sample == .text ? .damaged : .replacement
            }
                .buttonStyle(.ios(.secondary))
                .disabled(sample == .replacement)
                .accessibilityIdentifier("ios.files.offerImage")
                .task(id: sample) {
                    let name: String, bytes: Data
                    switch sample {
                    case .none: return
                    case .text: (name, bytes) = ("Build report.txt", Data("Build verified on Mac Studio.".utf8))
                    case .damaged: (name, bytes) = ("Damaged.png", Data([137, 80, 78, 71, 13, 10, 26, 10]))
                    case .replacement: (name, bytes) = ("Chart.png", IOSPreview.chartPNG())
                    }
                    let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                    guard let selection = NearbyFilePreview.Selection(file: "f_" + String(repeating: "1", count: 26),
                        mime: sample == .text ? "text/plain" : "image/png", bytes: bytes.count, sha256: digest) else { return }
                    publisher.attach(visit, subject: subject) { _, index in index == nil ? Data() : bytes }
                    reader.update(try? await publisher.approve(selection, subject: subject, visit: visit,
                                                               reviewedName: name))
                }
                .task(id: reader.pending) { [request = reader.pending] in
                    guard let request, !Task.isCancelled, reader.pending == request else { return }
                    let block = await publisher.frame(request.index, visit: visit)
                    guard !Task.isCancelled else { return }
                    try? reader.receive(block, for: request)
                }
                .onDisappear { publisher.detach(visit); reader.update(nil) }
        }
    }

    /// Change a saved PDF on the Mac while the phone is reading it. A second
    /// review is required before the revised copy can become a tab.
    private struct ReadingPreview: View {
        @MainActor private final class Saved { var revision = 1 }
        let store: IOSPoolStore
        @Binding var input: IOSPairedInput.Invitation?
        let reader: NearbyReading.Reader
        let step: UInt64
        @State private var publisher = NearbyReading.Publisher()
        @State private var visit = UUID()
        @State private var saved = Saved()

        var body: some View {
            let subject = FieldSubject(kind: .session, id: "studio-build", host: "studio", project: "vapor")
            Text("Reading summaries").font(IOSType.caption)
                .task(id: step) { [step] in
                    guard !Task.isCancelled else { return }
                    saved.revision = step == 0 ? 1 : 2
                    if step == 0 || step == 2 {
                        publisher.attach(visit, subject: subject)
                        let revision = saved.revision
                        let original = "## Preparation\n\nPrepare the build.\u{c}## Release\n\nPublish the archive."
                        let revised = "## Review\n\nCheck the signed archive.\u{c}## Preparation\n\nPrepare the build."
                            + "\n\n## Release\n\nPublish the archive.\u{c}"
                        _ = try? publisher.share(visit: visit, subject: subject, title: "Test flight",
                            site: "example.org", pdf: true, summary: step == 0 ? "Two stages." : "Three stages.",
                            markdown: step == 0 ? original : revised) { [saved] in
                            guard saved.revision == revision else { throw CancellationError() }
                        }
                    }
                    let current = await publisher.confirmed(visit: visit)
                    guard !Task.isCancelled else { return }
                    reader.update(current)
                    if step == 2, current != nil, let host = store.macChoices.host("studio"),
                       let match = try? SharedChapterInput(PairedInputLocator(code: PairedInputSession.syntheticCode())) {
                        input = IOSPairedInput.Invitation(match: match, host: host) { store.isPreview }
                    } else { input = nil }
                }
                .task(id: reader.pending) { [request = reader.pending] in
                    guard let request, reader.pending == request, !Task.isCancelled else { return }
                    let block = await publisher.frame(request.index, visit: visit)
                    guard !Task.isCancelled else { return }
                    try? reader.receive(block, for: request)
                }
                .onDisappear { publisher.detach(visit); reader.update(nil); input = nil }
        }
    }

    private struct SummaryPreview: View {
        let store: IOSPoolStore
        @Binding var input: IOSPairedInput.Invitation?
        var step: UInt64?
        var offerInput = true
        var files: NearbyFilePreview.Reader?
        var headline: String?
        @State private var expand: Int?
        @State private var opened = false

        var body: some View {
            if opened {
                let advanced = (step ?? 0) >= 2
                let turns = expand == 1 ? #","turns":["Built the app.","Signed the archive."]"# : ""
                let active = expand != 3 ? "" : advanced
                    ? #","turns":["Checked the icons.","Verified the signature."]"#
                    : #","turns":["Checked the icons."]"#
                let latest = advanced ? "Uploaded the release." : "Verified the signature."
                let chapter = step == 5 ? latest : "Published the build."
                let next = advanced ? #",{"first":5,"last":5,"summary":"\#(chapter)"}"# : ""
                let data = Data("""
                {"chapters":[{"first":1,"last":2,"summary":"Prepared the build."\(turns)},
                  {"first":3,"last":\(step == nil ? 3 : 4),"summary":"Started release checks."\(active)}\(next)],
                 "latest":"\(latest)","pending":\(step == 1)}
                """.utf8)
                if let page = try? SharedChapterHistory.read(data, expand: expand) {
                    if let files { FilePreviewFixture(reader: files, startWithText: false) }
                    IOSChapterHistoryCard(page: page, expand: $expand, headline: headline)
                        .onAppear {
                            guard offerInput, let host = store.macChoices.host("studio"),
                                  let match = try? SharedChapterInput(PairedInputLocator(code: PairedInputSession.syntheticCode()))
                            else { return }
                            input = IOSPairedInput.Invitation(match: match, host: host) { store.isPreview }
                        }
                        .onDisappear { input = nil }
                }
            } else {
                Button("Read summaries") { opened = true }
                    .buttonStyle(.ios(.secondary, fill: true))
                    .accessibilityIdentifier("ios.history.read")
            }
        }
    }

    /// Hold each synthetic update until the test has inspected the open session.
    @ViewBuilder static func activityControl(in store: IOSPoolStore, for task: TaskRecord) -> some View {
        let mode = ProcessInfo.processInfo.environment["VAPOR_IOS_ACTIVITY_UPDATES"] ?? ""
        let limit: UInt64 = mode == "1" ? 7 : 5
        if store.isPreview, IOSPreviewScenario.current == .sessionRowActions,
           ["1", "scrolled", "browser", "history", "live-history", "handoff", "reading", "files", "folder", "music",
            "turn-image", "turn-reply", "forum-image"].contains(mode),
           task.hostId == "studio", task.id == "studio-build", (now..<(now + limit)).contains(store.nowSecs) {
            let tick = store.nowSecs
            Button("Next") {
                guard store.nowSecs == tick, store.sessionSelection.detail?.matches(task) == true else { return }
                store.nowSecs = tick + 1
                advanceActivity(&store.state, step: Int(tick + 1 - now))
            }
            .buttonStyle(.ios(.ghost))
            .accessibilityIdentifier("ios.preview.next")
        }
    }

    private static func advanceActivity(_ state: inout PoolState, step: Int) {
        guard let row = state.tasks.first(where: { $0.hostId == "studio" && $0.id == "studio-build" }) else { return }
        if musicFiles {
            state.projects = step == 1 ? [] : workspace(.sessionRowActions).projects
            return
        }
        if ProcessInfo.processInfo.environment["VAPOR_IOS_ACTIVITY_UPDATES"] == "handoff" {
            advanceHandoff(&state, row: row, step: step)
            return
        }
        // Only state changes during the final two events. A paired Mac can
        // send both within the same second, before its next tool headline.
        let timestamp = step > 5 ? row.updatedAtSecs : now + UInt64(step)
        let attention: TaskAttention?
        var facets = [String: JSONValue]()
        let mode = ProcessInfo.processInfo.environment["VAPOR_IOS_ACTIVITY_UPDATES"]
        let browser = mode == "browser"
        let live = mode == "live-history" || mode == "folder" || mode == "reading" || forumImage
        switch step {
        case 1...2 where live:
            attention = nil
        case 1...4 where browser:
            let permission = step == 4
            attention = TaskAttention(kind: permission ? .permission : .question,
                                      message: permission ? "Review changes" : "Continue in Vapor Browser.",
                                      sinceSecs: timestamp)
            facets["vapor.browser"] = .object([
                "request_id": .string(String(repeating: step == 1 ? "a" : "b", count: 64)),
                "kind": .string(step == 1 ? "pick" : "handoff"), "primary": .bool(!permission),
                "count": .int(1), "shared": .bool(step >= 3), "since_secs": .int(Int64(timestamp))
            ])
        case 1: attention = TaskAttention(kind: .question, message: "Run the **tests** again?", sinceSecs: timestamp)
        case 2: attention = TaskAttention(kind: .permission, message: "Review **the**  file change.", sinceSecs: timestamp)
        case 3:
            state.connection = .reconnecting(attempt: 1, nextRetrySecs: 1)
            return
        default:
            state.connection = .connected(hasInitialSnapshot: true)
            attention = nil
        }
        // Older clients can resume with the prior question or request as their headline.
        let sameResult = mode == "live-history" && step == 5
        let headline = sameResult ? "Uploaded the release." : live && step == 2 ? "Running commands"
            : step == 5 || (live && step == 1) ? "Editing files" : attention?.message ?? row.headline
        let phase: TaskState = switch step {
        case 5 where sameResult: .idle
        case 6: .waiting
        case 7: .idle
        default: attention == nil ? .working : .waiting
        }
        let changed = TaskRecord(id: row.id, prompt: row.prompt, title: row.title, provider: row.provider,
            cwd: row.cwd, project: row.project, rexSession: row.rexSession, rexWindow: row.rexWindow,
            state: phase, headline: headline, createdAtSecs: row.createdAtSecs,
            updatedAtSecs: timestamp, hostId: row.hostId, attention: attention, facets: facets)
        _ = PoolReducer.reduce(state: &state, event: .taskUpdated(changed), nowSecs: timestamp, hostId: row.hostId)
    }

    private static func advanceHandoff(_ state: inout PoolState, row: TaskRecord, step: Int) {
        guard let wrapper = row.sessionId, let account = row.accountId else { return }
        let timestamp = now + UInt64(step)
        let headline: String
        switch step {
        case 1: headline = "Reading files"
        case 2: headline = "Thinking"
        case 3:
            let receipt = HandoffReceipt(sessionId: wrapper, swapEpoch: 1, fromAccount: account, toAccount: "claude:next",
                                         toProvider: .claude, committedAtSecs: timestamp)
            _ = PoolReducer.reduce(state: &state, event: .handoffCommitted(receipt), nowSecs: timestamp, hostId: row.hostId)
            headline = "Running commands /private/fixture"
        case 4: headline = "Searching"
        default:
            state.connection = .reconnecting(attempt: 1, nextRetrySecs: 1)
            return
        }
        let changed = TaskRecord(id: row.id, prompt: row.prompt, title: row.title, provider: step < 3 ? .codex : .claude,
            cwd: row.cwd, project: row.project, rexSession: row.rexSession, rexWindow: row.rexWindow,
            accountId: step < 3 ? account : "claude:next", sessionId: wrapper, state: .working, headline: headline,
            createdAtSecs: row.createdAtSecs, updatedAtSecs: timestamp, hostId: row.hostId)
        _ = PoolReducer.reduce(state: &state, event: .taskUpdated(changed), nowSecs: timestamp, hostId: row.hostId)
    }
    #endif

    /// Exercise the native editor and its recording boundaries without an audio input.
    static func prepareDocument(in draft: CurrentPromptDraft) async {
        guard draft.body.isEmpty else { return }
        draft.prepareDestination(host: "studio")
        draft.edit(text: "Write the release notes from these recordings.\n\n")
        draft.appendSpeech("We tested the reconnect flow on the train. The prompt stayed in the editor through both tunnels.", id: UUID())
        draft.edit(text: draft.body.text + "\n\nInclude the fix from design review.\n\n")
        let second = UUID()
        draft.appendSpeech("Move the recording controls above the keyboard so the stop button stays in reach.", id: second)
        let job = draft.transform(second, with: .summarize) { _, _ in "Keep Stop above the keyboard." }
        draft.edit(text: draft.body.text + "\n\nUse two bullet points.")
        await job?.value
    }

    static func writeCheckpoint(_ store: IOSPoolStore, voiceComposerReady: Bool? = nil, forumReady: Bool? = nil,
                                missionReady: Bool? = nil, appsReady: Bool? = nil) {
        guard let scenario = IOSPreviewScenario.current else { return }
        let valid: Bool
        switch scenario {
        case .noMacs:
            valid = store.isSignedIn && store.state.hosts.isEmpty && store.selectedTab == .tasks
                && CompanionListPlaceholder(state: store.state, list: .sessions) == .unpaired
        case .offlineMac:
            valid = store.state.filteredTasks.isEmpty && store.selectedTab == .tasks && store.state.selectedHostId == "laptop"
                && store.state.hostName(for: "laptop") == "Linux PC"
                && CompanionListPlaceholder(state: store.state, list: .sessions) == .offline(canSwitch: true)
        case .emptySessions:
            valid = store.state.filteredTasks.isEmpty && store.selectedTab == .tasks
                && CompanionListPlaceholder(state: store.state, list: .sessions) == .emptySessions
        case .emptyPool:
            valid = store.state.filteredAccounts.isEmpty && store.selectedTab == .pool
                && CompanionListPlaceholder(state: store.state, list: .pool) == .emptyPool
        case .appsEmpty, .appsItems, .appsDesign, .appsShare:
            guard let appsReady else { return }
            let entry = scenario == .appsEmpty ? !store.isSignedIn : store.isSignedIn && store.selectedTab == .apps
            valid = appsReady && entry && store.state.hosts.isEmpty
                && store.state.accounts.isEmpty && store.state.tasks.isEmpty
        case .missionDetail, .missionRecovery, .missionPoolUpdate, .missionAnswerReceived, .missionPassFuel, .missionBrief,
             .missionQuestion, .missionChatUnconfirmed, .missionNextQuestion, .missionSchedule, .missionScheduleReview:
            guard let missionReady else { return }
            valid = missionReady && store.selectedTab == .tasks && store.state.selectedHostId == "studio"
        case .forumInlinePanel, .forumDocuments, .forumWorkflow, .offlineForumPrepare, .offlineForumEdit, .offlineForumReopened:
            guard let forumReady else { return }
            valid = forumReady && store.selectedTab == .forum && store.isSignedIn
        case .composerKeyboard:
            guard let voiceComposerReady else { return }
            valid = voiceComposerReady && keyboardVisible && store.isSignedIn
        case .voiceComposer, .transcriptDocument:
            guard let voiceComposerReady else { return }
            valid = voiceComposerReady && store.isSignedIn && store.state.selectedHostId == "studio"
        case .sessionDetail, .terminalDetail:
            let terminal = scenario == .terminalDetail
            let id = terminal ? "studio:studio-build" : "studio:studio-review"
            let row = store.state.filteredTasks.first { $0.hostIdentity == id }
            let correctDetails = row.map { task in
                let prompt = SessionFacts.distinctPrompt(task, title: SessionDisplay(task).title)
                if terminal {
                    return prompt == nil && SessionFacts.rexPath(task) == nil && task.isTerminalSession
                        && SessionDisplay(task).activity == "Running commands"
                }
                return prompt != nil && SessionFacts.rexPath(task) == "vapor / review" && task.needsYou
            } ?? false
            valid = store.selectedTab == .tasks && store.inspectedTaskIdentity == id && store.sessionSelection.pending == nil && correctDetails
        case .onboarding:
            valid = !store.isSignedIn && store.state.accounts.isEmpty && store.errorMessage == nil
        case .tasks, .sessionRowActions, .compactPrompt, .sessionArchive:
            let extra = scenario == .sessionRowActions ? laterSessions.count : 0
            valid = store.isSignedIn && store.billing?.hasRelayAccess == true && store.state.hosts.count == 2
                && store.state.filteredTasks.count == 2 + extra && store.state.filteredTasks.allSatisfy { $0.hostId == "studio" }
                && (scenario != .tasks || store.state.filteredTasks.filter(\.needsYou).map(\.id) == ["studio-review"])
        case .pool:
            valid = store.isSignedIn && store.selectedTab == .pool && store.state.accounts.count == 2
                && store.state.filteredTasks.filter(\.needsYou).map(\.id) == ["studio-review"]
                && store.state.filteredAccounts.count == 1 && store.state.filteredAccounts.first?.hostId == "studio"
        #if targetEnvironment(simulator)
        case .sessionAlert, .browserTab:
            return
        #endif
        case .accessRetry, .savedMacs:
            // Driven by CompanionRecoveryTests through the same controls as a paired iPhone.
            return
        case .subscriptionExpired:
            valid = store.isSignedIn && store.state.subscriptionRequired && store.state.accounts.isEmpty
                && store.state.tasks.isEmpty && store.state.leases.isEmpty && store.state.hosts.isEmpty
        case .authExpired:
            valid = !store.isSignedIn && store.state.accounts.isEmpty && store.state.tasks.isEmpty && store.errorMessage != nil
        case .deviceApproval:
            valid = !store.isSignedIn && store.isSigningIn && store.deviceAuth?.userCode == "VAPR-1234"
        }
        let checkpoint: [String: Any] = [
            "processIdentifier": ProcessInfo.processInfo.processIdentifier,
            "scenario": scenario.rawValue, "passed": valid && IOSPreviewNetworkBlocker.requestCount == 0,
            "signedIn": store.isSignedIn, "selectedTab": store.selectedTab.rawValue,
            "hostCount": store.state.hosts.count, "accountCount": store.state.accounts.count,
            "visibleAccountCount": store.state.filteredAccounts.count, "taskCount": store.state.tasks.count,
            "visibleTaskIds": store.state.filteredTasks.map(\.id),
            "subscriptionRequired": store.state.subscriptionRequired,
            "hasError": store.errorMessage != nil, "networkAttempts": IOSPreviewNetworkBlocker.requestCount,
            "keychainLoaded": false, "pushRegistrationRequested": false,
        ]
        do {
            let documents = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            let data = try JSONSerialization.data(withJSONObject: checkpoint, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: documents.appendingPathComponent("preview-checkpoint.json"), options: .atomic)
        } catch {
            // The runner fails if no checkpoint is produced.
            print("iOS preview checkpoint failed: \(error.localizedDescription)")
        }
    }

    private static func account(host: String) -> AccountRecord {
        AccountRecord(id: "codex:work", label: "Work", provider: .codex, hostId: host, readiness: .ready,
            usage: UsageSnapshot(observedAtSecs: now - 10,
                fiveHour: QuotaWindow(used: 3_400, resetsAtSecs: now + 7_200, windowSecs: 18_000),
                weekly: QuotaWindow(used: 5_800, resetsAtSecs: now + 172_800, windowSecs: 604_800)),
            activeSessions: host == "studio" ? 2 : 0)
    }

    private static func task(id: String, host: String, title: String, state: TaskState, headline: String,
                             prompt: String? = nil, question: Bool = false, terminal: Bool = false,
                             folder: String? = nil) -> TaskRecord {
        let sessionBound = id == "studio-build" &&
            ["handoff", "turn-image", "turn-reply", "session-apps", "kept-session"]
                .contains(ProcessInfo.processInfo.environment["VAPOR_IOS_ACTIVITY_UPDATES"] ?? "")
        #if targetEnvironment(simulator)
        let sessionPID: UInt32? = sessionBound && sessionMission ? 517 : nil
        #else
        let sessionPID: UInt32? = nil
        #endif
        return TaskRecord(id: id, prompt: prompt ?? title, title: title, provider: .codex, cwd: folder ?? "/home/dev/src/vapor", project: "vapor",
            rexSession: terminal ? "" : "vapor", rexWindow: terminal ? nil : "review",
            accountId: sessionBound ? "codex:work" : nil, sessionId: sessionBound ? "build-wrapper" : nil,
            pid: sessionPID, state: state, headline: headline,
            createdAtSecs: now - 600, updatedAtSecs: now - 30, hostId: host,
            attention: question ? TaskAttention(kind: .question, message: headline, sinceSecs: now - 30) : nil,
            origin: terminal ? .terminal : nil)
    }
}

/// Defense in depth: an accidental preview action cannot reach a live service.
final class IOSPreviewNetworkBlocker: URLProtocol, @unchecked Sendable {
    private final class Counter: @unchecked Sendable {
        let lock = NSLock()
        var value = 0
        var checks = 0
        var buildWithdrawn = false
        var forumSnapshot: Data?
    }
    private static let counter = Counter()
    static var requestCount: Int { counter.lock.withLock { counter.value } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    #if targetEnvironment(simulator)
    static func prepareForumImage(_ data: Data?) {
        counter.lock.withLock { counter.forumSnapshot = data }
    }

    /// Read through the real relay client. The active Mission disappears when
    /// opened, leaving its running session reachable from the next list.
    private func mixedReply(_ url: URL) -> (Int, Data)? {
        guard request.httpMethod == "GET", let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        let host = [URLQueryItem(name: "host_id", value: "studio")]
        let page = host + [URLQueryItem(name: "limit", value: String(MissionWire.pageSize))]
        func row(_ id: String, _ title: String, running: Bool) -> [String: Any] {
            [
                "host": "studio", "id": id, "revision": 4, "balance_microfuel": 12_000_000,
                "status": running ? "active" : "paused", "pending_wake": false, "goals": [],
                "active_run_id": (running ? "studio-build" : nil) as Any,
                "brief": [
                    "title": title, "project": "vapor", "cwd": "/home/dev/src/vapor",
                    "instructions": "Check the release notes before publishing.", "work_class": "routine",
                    "daily_microfuel": 20_000_000, "capacity_microfuel": 30_000_000,
                    "estimate_microfuel": 1_000_000, "wake": ["kind": "manual"]
                ]
            ]
        }
        var notes = row("notes", "Review release notes", running: false)
        notes["last_result"] = """
        Checked the release checklist. One item still needs a review before the build can ship.

        The installation guide uses the current command and links to the latest build. The draft includes the changes to the phone app.

        Confirm the two screenshots before publishing.
        """
        notes["last_summary"] = "Untrusted relay summary"
        let body: [String: Any]
        switch url.path {
        case "/api/relay/v1/missions" where query == page:
            let withdrawn = Self.counter.lock.withLock { Self.counter.buildWithdrawn }
            let rows = withdrawn ? [notes] : [notes, row("publish", "Ship the build", running: true)]
            body = ["host": "studio", "missions": rows, "next_cursor": NSNull()]
        case "/api/relay/v1/missions/notes" where query == host:
            body = notes
        case "/api/relay/v1/missions/notes/passes" where query == page:
            body = ["host": "studio", "passes": [], "next_cursor": NSNull()]
        case "/api/relay/v1/missions/publish" where query == host:
            Self.counter.lock.withLock { Self.counter.buildWithdrawn = true }
            return (404, Data("{}".utf8))
        default: return nil
        }
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        return (200, data)
    }

    // Validate only the synthetic draft in memory. URLSession may move it into a stream.
    private func matchesLinkDraft(on url: URL) -> Bool {
        guard request.value(forHTTPHeaderField: "X-Vapor-Prompt-Author") == "person",
              URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems == [URLQueryItem(name: "host_id", value: "studio")]
        else { return false }
        var bytes = request.httpBody ?? Data()
        if let stream = request.httpBodyStream, bytes.isEmpty {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 1024)
            while bytes.count <= 8192 {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count >= 0 else { return false }
                if count == 0 { break }
                bytes.append(contentsOf: buffer.prefix(count))
            }
        }
        guard bytes.count <= 8192, let launch = try? JSONDecoder().decode(DispatchRequest.self, from: bytes) else { return false }
        return launch.prompt == "https://example.org/reading" && launch.hostId == "studio"
            && launch.route != nil && launch.capture == nil
    }
    #endif

    override func startLoading() {
        #if targetEnvironment(simulator)
        if IOSPreview.forumImage, request.httpMethod == "GET", let url = request.url,
           url.path == "/api/relay/v1/forum/snapshot",
           URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ==
              [URLQueryItem(name: "host_id", value: "studio"), URLQueryItem(name: "project", value: "vapor")],
           let data = Self.counter.lock.withLock({ Self.counter.forumSnapshot }),
           let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if IOSPreview.mixedGrid, let url = request.url, let (status, data) = mixedReply(url),
           let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let draft = (IOSPreviewScenario.current == .sessionRowActions || IOSPreviewScenario.current == .compactPrompt)
            && IOSPreviewScenario.draftTestID != nil
        if draft, request.httpMethod == "GET", let url = request.url, url.path == "/api/relay/v1/missions",
           URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.filter({ $0.name == "host_id" }).map(\.value) == ["studio"],
           let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"host":"studio","missions":[],"next_cursor":null}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let malformed = draft && ProcessInfo.processInfo.environment["VAPOR_IOS_DRAFT_MALFORMED_REPLY"] == "1"
        if malformed, request.httpMethod == "GET", let url = request.url, url.path == "/api/relay/v2/meta",
           let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) {
            let first = Self.counter.lock.withLock {
                Self.counter.checks += 1
                return Self.counter.checks == 1
            }
            if first {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotParseResponse))
            } else {
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(#"{"host":"studio","features":[{"name":"dispatch-model-selection","levels":[]}]}"#.utf8))
                client?.urlProtocolDidFinishLoading(self)
            }
            return
        }
        if draft, let id = IOSPreviewScenario.draftTestID, request.httpMethod == "POST", let url = request.url,
           url.path == (malformed ? "/api/relay/v2/dispatch" : "/api/relay/v1/dispatch") {
            if malformed && !matchesLinkDraft(on: url) {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            // Count POSTs across relaunches of this test's app without recording the request.
            let attempt = Self.counter.lock.withLock { () -> UInt8 in
                Self.counter.value += 1
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("launches-" + id.uuidString)
                let count = min((try? Data(contentsOf: file))?.first ?? 0, 2) + 1
                // The link fixture loses its first capability lookup. Each deliberate
                // dispatch thereafter needs its own fresh capability response.
                guard !malformed || Self.counter.checks == Int(count) + 1 else { return 0 }
                do { try Data([count]).write(to: file, options: .atomic) }
                catch { return 0 }
                return count
            }
            // Only the second POST succeeds. An accidental retry consumes this reply.
            let task = TaskRecord(id: "confirmed-repeat", prompt: malformed ? "https://example.org/reading" : "sample", title: "Sample", provider: .codex,
                                  cwd: "/home/dev/src/vapor", project: "vapor", rexSession: "vapor", state: .working,
                                  headline: "Working", createdAtSecs: 1_765_000_600, updatedAtSecs: 1_765_000_600, hostId: "studio")
            if attempt == 2, let data = try? JSONEncoder().encode(DispatchResponse(task: task)),
               let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) {
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } else {
                client?.urlProtocol(self, didFailWithError: URLError(malformed ? .cannotParseResponse : .timedOut))
            }
            return
        }
        if IOSPreviewScenario.current == .accessRetry, request.httpMethod == "GET",
           let url = request.url, url.path == "/api/billing/status",
           let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) {
            let attempt = Self.counter.lock.withLock {
                Self.counter.checks += 1
                return Self.counter.checks
            }
            if attempt == 1 {
                client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            } else {
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(#"{"plan":"pro","free":true,"active":true,"subscription_required":false}"#.utf8))
                client?.urlProtocolDidFinishLoading(self)
            }
            return
        }
        #endif
        Self.counter.lock.withLock { Self.counter.value += 1 }
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() { }
}
#endif
