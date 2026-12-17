// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import XCTest
import VaporML
import VaporMacCore
@testable import VaporUI
@testable import VaporSpeechCore
@testable import VaporApp

/// The store's speech routes with a fake audio input: the input opens only for a key owner,
/// every teardown route releases it, and no route loses words. CI only.
@MainActor
final class SpeechStoreTests: XCTestCase {
    private var store: PoolStore!
    private var capturedVocabulary: SpeechKeywordVocabulary?
    private var captures: [FakeSpeechCapture] = []
    private var authorized = true
    private var accessRequest: CheckedContinuation<Bool, Never>?
    private var keys: [UUID: Bool] = [:]
    /// False while the window is ordered in but not yet reported on screen.
    private var onScreen: [UUID: Bool] = [:]
    private var tokens: [UUID: UUID] = [:]
    private let first = UUID()
    private let second = UUID()
    /// Every timed wait in the store runs on this clock; no test here reads wall time.
    private var clock: ManualSpeechClock!

    override func setUp() async throws {
        // Speech accessibility announcements need an application, including in a focused headless run.
        _ = NSApplication.shared
        let marks = FileManager.default.temporaryDirectory
            .appendingPathComponent("speech-store-\(UUID().uuidString).json")
        store = PoolStore(environment: ["VAPOR_DAEMON_URL": "http://127.0.0.1:1", "VAPOR_MAC_LOG_PATH": "/dev/null"],
                          allowConnections: false, marksURL: marks)
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.speechServices = SpeechServices(
            makeCapture: { [unowned self] vocabulary in
                self.capturedVocabulary = vocabulary
                let capture = FakeSpeechCapture()
                self.captures.append(capture)
                return capture
            },
            modelAvailable: { true },
            checkAuthorization: { [unowned self] reply in reply(self.authorized ? .granted : .notDetermined) },
            requestAccess: { [unowned self] in
                await withCheckedContinuation { self.accessRequest = $0 }
            }
        )
        clock = ManualSpeechClock()
        store.speechServices.clock = clock.speechClock
        register(first)
    }

    override func tearDown() async throws {
        clock.releaseAll()
        await settle()
    }

    private func register(_ composer: UUID, key: Bool = true) {
        keys[composer] = key
        tokens[composer] = store.registerSpeechComposer(composer) { [unowned self] in
            let key = self.keys[composer] ?? false
            return SpeechOwnerWindow(isKey: key, isVisible: key, isUnoccluded: self.onScreen[composer] ?? true, hasScreen: true)
        }
    }

    private func unregister(_ composer: UUID) {
        if let token = tokens[composer] { store.unregisterSpeechComposer(composer, token: token) }
    }

    private var capture: FakeSpeechCapture? { captures.last }

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    func testMicDuringCancellationCannotRestartDownloadOrCancelARetry() async throws {
        let fallback = FeatureDownloads.Item(id: .dictation, bytes: 632_165_199, phase: .available)
        var starts = 0
        let downloads = FeatureDownloads(read: { [fallback] }, fetch: { _, _, _ in
            starts += 1
            try await Task.sleep(for: .seconds(8))
        })
        store.featureDownloads = downloads
        downloads.start(automatic: true)
        await downloads.inspection?.value
        store.speechServices.modelAvailable = { false }
        downloads.download(.dictation)
        let original = try XCTUnwrap(downloads.jobs[.dictation])
        downloads.cancel(.dictation)
        store.toggleSpeech(from: first)
        let oldCancel = try XCTUnwrap(store.notice?.primaryAction)
        await original.value
        await settle()
        XCTAssertEqual(starts, 0)
        XCTAssertTrue(downloads.jobs.isEmpty)
        XCTAssertNil(store.notice)
        downloads.download(.dictation)
        let retry = try XCTUnwrap(downloads.jobs[.dictation])
        oldCancel.perform()
        XCTAssertFalse(retry.isCancelled)
        downloads.cancel(.dictation)
        await retry.value
        XCTAssertTrue(captures.isEmpty)
    }

    func testMicAndSettingsShareACancellableDownloadWithoutStartingRecording() async throws {
        let required = FeatureDownloads.Item(id: .dictation, bytes: 632_165_199, phase: .available)
        var starts = 0
        let downloads = FeatureDownloads(read: { [required] }, fetch: { item, automatic, _ in
            XCTAssertFalse(automatic)
            XCTAssertEqual(item.id, .dictation)
            starts += 1
            try await Task.sleep(for: .seconds(8))
        })
        store.featureDownloads = downloads
        downloads.start(automatic: true)
        await downloads.inspection?.value
        store.speechServices.modelAvailable = { false }
        store.toggleSpeech(from: first)
        XCTAssertEqual(store.notice?.message, SpeechControlWords.downloadNotice)
        XCTAssertTrue(downloads.jobs.isEmpty)
        store.notice?.primaryAction?.perform()
        await settle()
        let job = try XCTUnwrap(downloads.jobs[.dictation])
        defer { job.cancel() }
        XCTAssertEqual(store.notice?.primaryAction?.label, "Cancel")
        var showedDownloads = false
        store.onNavigate = { if case .settings(.general) = $0 { showedDownloads = true } }
        XCTAssertEqual(store.notice?.secondaryAction?.label, "View progress")
        store.notice?.secondaryAction?.perform()
        XCTAssertTrue(showedDownloads)
        downloads.download(.dictation)
        downloads.cancel(.dictation)
        await job.value
        await settle()
        XCTAssertEqual(starts, 1)
        XCTAssertNil(store.notice)
        XCTAssertTrue(captures.isEmpty)
        downloads.download(.dictation)
        let next = try XCTUnwrap(downloads.jobs[.dictation])
        defer { next.cancel() }
        store.toggleSpeech(from: first)
        await settle()
        XCTAssertEqual(store.notice?.primaryAction?.label, "Cancel")
        store.notice?.primaryAction?.perform()
        await next.value
        await settle()
        XCTAssertTrue(next.isCancelled)
        XCTAssertEqual(starts, 2)
        XCTAssertTrue(captures.isEmpty)
    }

    private func startListening(in composer: UUID? = nil) {
        store.toggleSpeech(from: composer ?? first)
        XCTAssertEqual(store.speech.phase, .listening)
        XCTAssertTrue(capture?.isCapturing == true)
    }

    // spec[verify app.notes.transcribe]
    func testFinishingMeetingReleasesTheMicBeforeTheDraftBecomesAvailable() async throws {
        store.dispatchPrompt = "Unsent"
        store.recordMeeting(from: first)
        let microphone = try XCTUnwrap(capture)
        microphone.say("Discussed release")
        XCTAssertTrue(store.isMicrophoneOpen)
        XCTAssertFalse(store.finishingMeeting)
        store.finishSpeech()
        XCTAssertFalse(store.isMicrophoneOpen)
        XCTAssertTrue(store.finishingMeeting)
        XCTAssertFalse(store.speechSend())
        XCTAssertEqual(DispatchBar.sendDisabledReason(store), "Wait for the meeting transcript to finish.")
        store.recordMeeting(from: first)
        XCTAssertEqual(captures.count, 1)
        await settle()
        XCTAssertFalse(store.finishingMeeting)
        XCTAssertNil(store.meetingCapture)
        XCTAssertEqual(store.currentDraft.meeting.draft.body.text, "Discussed release")
        XCTAssertEqual(store.dispatchPrompt, "Unsent")
    }

    func testMeetingKeepsTheMicIndicatorWhileTheDeviceStillHoldsInput() async throws {
        store.recordMeeting(from: first)
        let microphone = try XCTUnwrap(capture)
        microphone.holdsInputAfterFinish = true
        store.finishSpeech()
        XCTAssertTrue(store.isMicrophoneOpen)
        XCTAssertFalse(store.finishingMeeting)
        microphone.releaseInput()
        XCTAssertTrue(store.finishingMeeting)
        await settle()
        XCTAssertFalse(store.isMicrophoneOpen)
        XCTAssertFalse(store.finishingMeeting)
    }

    // spec[verify app.notes.transcribe]
    func testMeetingSegmentsSurviveCaptureLossWithoutEnteringThePrompt() async throws {
        store.dispatchPrompt = "Keep this draft"
        store.recordMeeting(from: first)
        XCTAssertTrue(store.speech.continuesInBackground)
        let microphone = try XCTUnwrap(capture)
        microphone.say("First")
        microphone.say("decision")
        XCTAssertFalse(store.speechSend())
        XCTAssertEqual(store.dispatchPrompt, "Keep this draft")
        microphone.loseInput()
        await settle()
        XCTAssertNil(store.meetingCapture)
        XCTAssertNil(store.speechInsertion)
        XCTAssertFalse(store.speech.isMicrophoneOpen)
        let meeting = store.currentDraft.meeting
        XCTAssertEqual(meeting.draft.body.text, "First decision")
        XCTAssertEqual(microphone.deliveries, 1)
        store.recordMeeting(from: first)
        let resumed = try XCTUnwrap(capture)
        resumed.say("Second decision")
        store.finishSpeech()
        await settle()
        XCTAssertEqual(meeting.draft.body.text, "First decision Second decision")
        XCTAssertEqual(meeting.draft.transcripts.count, 1)
        XCTAssertEqual(store.dispatchPrompt, "Keep this draft")
        XCTAssertNil(store.speechInsertion)
    }

    // spec[verify ui.action.primary] spec[verify ui.button.effect]
    func testNarrowPromptToolsStayTogetherAndLeaveRoomForRecordingAndSend() async throws {
        store.selectedProvider = .antigravity
        store.dispatchPrompt = "Review the build"
        @ViewBuilder func content(_ speech: SpeechControl?) -> some View {
            let bar = DispatchBar(store: store, overlayCoordinator: VaporOverlayCoordinator())
            if let speech {
                bar.controlRow(speech: speech)
                    .padding(.horizontal, VaporTheme.horizontalMargin)
            } else {
                bar
            }
        }
        func controls(width: CGFloat, speech: SpeechControl? = nil) throws -> [String: CGRect] {
            let bar = content(speech)
                .environment(\.accessibilityEnabled, true)
                .dynamicTypeSize(.accessibility3)
            let host = NSHostingView(rootView: bar)
            host.sizingOptions = []
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: 400),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            var frames = [String: CGRect]()
            func collect(_ item: NSObject, _ depth: Int = 0) {
                guard depth < 32 else { return }
                if let id = (item as AnyObject).accessibilityIdentifier?(), id.hasPrefix("vapor.dispatch."),
                   let frame = (item as AnyObject).accessibilityFrame?() {
                    frames[id] = frame
                } else if let children = (item as AnyObject).accessibilityChildren?() as? [NSObject] {
                    for child in children { collect(child, depth + 1) }
                }
            }
            collect(host)
            let bounds = window.convertToScreen(host.convert(host.bounds, to: nil))
            for id in ["model", "attach", "dictate", "send"] + (store.speech.phase == .paused ? ["speech.done"] : []) {
                let frame = try XCTUnwrap(frames["vapor.dispatch." + id], id)
                XCTAssertGreaterThan(frame.width, 0, id)
                XCTAssertTrue(bounds.insetBy(dx: -1, dy: -1).contains(frame), "\(id) \(frame) in \(bounds)")
            }
            return frames
        }
        for width: CGFloat in [232, 410] {
            let idle = try controls(width: width)
            let mic = try XCTUnwrap(idle["vapor.dispatch.dictate"])
            let attach = try XCTUnwrap(idle["vapor.dispatch.attach"])
            XCTAssertLessThanOrEqual(mic.height, DispatchBar.controlHeight + 1)
            XCTAssertEqual(mic.midY, attach.midY, accuracy: 1)
            XCTAssertGreaterThanOrEqual(mic.minX, attach.maxX)
            XCTAssertLessThanOrEqual(mic.minX - attach.maxX, 8)
        }
        startListening()
        _ = try controls(width: 232)
        keys[first] = false
        store.enforceSpeechOwner()
        await settle()
        XCTAssertEqual(store.speech.phase, .paused)
        let regular = VaporFontRegistry.isRegularAvailable, bold = VaporFontRegistry.isBoldAvailable
        defer { VaporFontRegistry.setAvailable(regular: regular, bold: bold) }
        VaporFonts.register()
        for custom in [true, false] {
            if !custom { VaporFontRegistry.setAvailable(regular: false, bold: false) }
            let start = Date(timeIntervalSince1970: 100)
            for seconds: TimeInterval in [50, 627, 3690, 41218] {
                var speech = SpeechControl()
                _ = speech.press(at: start)
                speech.started(at: start)
                _ = speech.press(at: start.addingTimeInterval(seconds))
                _ = speech.transcribed("Review", error: nil)
                XCTAssertEqual(speech.phase, .paused)
                let natural = NSHostingView(rootView: SpeechControlButton(
                    control: speech, levels: [], isEnabled: true, onPress: {}, onFinish: {}
                ).dynamicTypeSize(.accessibility3)).fittingSize.width
                for width: CGFloat in [232, 264, 410] {
                    let paused = try controls(width: width, speech: speech)
                    let resume = try XCTUnwrap(paused["vapor.dispatch.dictate"])
                    let done = try XCTUnwrap(paused["vapor.dispatch.speech.done"])
                    let send = try XCTUnwrap(paused["vapor.dispatch.send"])
                    XCTAssertFalse(done.intersects(send))
                    // Both buttons can fit while SwiftUI shortens Resume inside its capsule.
                    XCTAssertEqual(done.maxX - resume.minX, natural, accuracy: 1,
                                   "\(width) pt, \(seconds) s, bundled font \(custom)")
                }
            }
        }
    }

    func testOfflineTransitionKeepsTheNewSessionRecordingMounted() async throws {
        try await checkRecordingOwner(in: .newSession) { store.state.connection = .disconnected }
    }

    func testFirstSessionArrivingKeepsTheEmptyGridRecordingMounted() async throws {
        try await checkRecordingOwner(in: .sessions) {
            store.state.tasks = [TaskRecord(id: "other", prompt: "Check the build", title: "Build", provider: .codex,
                                            cwd: "/work/app", project: "app", rexSession: "app", state: .working,
                                            headline: "", createdAtSecs: 1, updatedAtSecs: 2)]
        }
    }

    private func checkRecordingOwner(in pane: MainPane, change: () -> Void) async throws {
        let view = SnapshotRenderer.makeMainWindow(store: store) { model, _ in model.pane = pane }
        let frame = NSRect(origin: .zero, size: pane == .sessions ? MainWindowMetrics.minimumSize : MainWindowMetrics.defaultSize)
        let host = NSHostingView(rootView: view)
        host.frame = frame
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        func editor(in view: NSView) -> VaporComposerTextView? {
            if let editor = view as? VaporComposerTextView { return editor }
            for child in view.subviews {
                if let found = editor(in: child) { return found }
            }
            return nil
        }
        func layout() async {
            for _ in 0..<20 {
                host.layoutSubtreeIfNeeded()
                await Task.yield()
            }
        }
        await layout()
        let original = try XCTUnwrap(editor(in: host))
        let owner = try XCTUnwrap(original.delegate as? VaporComposerTextArea.Coordinator)
        // Simulate a key window without activating this offscreen test window.
        register(owner.composerID)
        owner.speechRegistration = tokens[owner.composerID]
        startListening(in: owner.composerID)
        store.setBackgroundRecording(true)
        await layout()
        change()
        if pane == .sessions { XCTAssertEqual(store.state.filteredTasks.count, 1) }
        await layout()
        XCTAssertTrue(editor(in: host) === original)
        XCTAssertTrue(capture?.isCapturing == true)
        store.finishSpeech()
        await layout()
    }

    // spec[verify writing.send.draft-only]
    func testFailedPromptWaitsForRecordingAndPendingWords() async throws {
        let row = PendingDispatch(prompt: "earlier prompt", composerText: "earlier prompt",
                                  project: nil, provider: nil, hostId: nil, createdAtSecs: 1)
        store.pendingDispatches.enqueue(row)
        startListening()
        // A refusal can arrive before the next recording has put any words in the editor.
        store.pendingDispatches.fail(row.id, message: "refused")
        XCTAssertFalse(store.canEditFailedDispatch)
        XCTAssertFalse(store.editFailedDispatch(row.id))

        capture?.say("next prompt")
        store.finishSpeech()
        XCTAssertFalse(store.canEditFailedDispatch)
        await settle()
        XCTAssertEqual(store.speech.phase, .idle)
        let request = try XCTUnwrap(store.speechInsertion)
        XCTAssertFalse(store.canEditFailedDispatch)
        XCTAssertFalse(store.editFailedDispatch(row.id))
        XCTAssertTrue(store.dispatchPrompt.isEmpty)
        XCTAssertEqual(store.pendingDispatches.pending.map(\.id), [row.id])

        store.dispatchPrompt = request.text
        store.speechInserted(request.id)
        XCTAssertEqual(store.dispatchPrompt, "next prompt")
        XCTAssertFalse(store.canEditFailedDispatch)
        store.dispatchPrompt = ""
        XCTAssertTrue(store.editFailedDispatch(row.id))
        XCTAssertEqual(store.dispatchPrompt, "earlier prompt")
        XCTAssertTrue(store.pendingDispatches.isEmpty)
    }

    func testDictationUsesOnlyRegisteredNamesFromItsOwnLocalHost() async {
        store.state.hosts = [HostSummary(hostId: "this-mac", name: "This Mac", online: true, lastSeenSecs: 1, projectCount: 2, activeTasks: 0)]
        store.state.projects = [
            ProjectInfo(name: "Mercury", path: "/private/unrelated", activeRexSession: false, worktreeOf: "Atlas", hostId: "this-mac"),
            ProjectInfo(name: "Hidden", path: "/other/private", activeRexSession: false, hostId: "other-mac"),
        ]
        startListening()
        XCTAssertEqual(capturedVocabulary, .init(projectNames: ["Mercury", "Atlas"], speakerNames: []))
        XCTAssertTrue(store.speechEscape())
        await settle()
        store.connectionModeOverride = .cloudRelay(baseURL: URL(string: "https://example.invalid")!, token: "fixture-only")
        startListening()
        XCTAssertEqual(capturedVocabulary, .init(projectNames: [], speakerNames: []))
    }

    // MARK: B1: the owner goes away while listening

    func testRemovingTheOwnerWhileListeningReleasesTheMicrophone() async {
        startListening()
        capture?.say("keep these words")
        unregister(first)
        XCTAssertFalse(capture?.isCapturing ?? true, "the input is released before the view goes")
        await settle()
        XCTAssertFalse(store.isMicrophoneOpen)
        XCTAssertEqual(store.dispatchPrompt, "keep these words", "with no composer, the words go at the end of the draft")
    }

    func testOnlyTheCurrentTakeCanKeepListeningWhileAnotherAppIsActive() async {
        startListening()
        store.setBackgroundRecording(true)
        keys[first] = false
        store.enforceSpeechOwner()
        store.speechTyped()
        XCTAssertTrue(store.isMicrophoneOpen)
        capture?.say("meeting")
        unregister(first)
        XCTAssertFalse(capture?.isCapturing ?? true)
        await settle()
        XCTAssertFalse(store.speech.continuesInBackground)
        XCTAssertEqual(store.dispatchPrompt, "meeting")
        XCTAssertEqual(store.currentDraft.transcripts.count, 1)
    }

    func testTheOwnersWindowLosingTheKeyboardPausesListening() async {
        startListening()
        keys[first] = false
        store.enforceSpeechOwner()
        XCTAssertFalse(capture?.isCapturing ?? true)
        await settle()
        XCTAssertEqual(store.speech.phase, .paused)
        XCTAssertFalse(store.isMicrophoneOpen)
    }

    func testAnotherVaporWindowTakingTheKeyboardPausesListening() async {
        startListening()
        register(second, key: true)
        keys[first] = false
        store.enforceSpeechOwner()
        await settle()
        XCTAssertEqual(store.speech.phase, .paused, "a recording continues only while its own window is key")
    }

    func testTheAppHidingPausesListening() async {
        startListening()
        store.closeMicrophone(.focusLost)
        XCTAssertFalse(capture?.isCapturing ?? true)
        await settle()
        XCTAssertFalse(store.isMicrophoneOpen)
    }

    func testThePanelClosingPausesListening() async {
        startListening()
        // Ordering the panel out takes its key status; closePanel then re-checks the owner.
        keys[first] = false
        store.enforceSpeechOwner()
        await settle()
        XCTAssertFalse(store.isMicrophoneOpen)
    }

    func testAKeyOwnerKeepsListening() {
        startListening()
        store.enforceSpeechOwner()
        XCTAssertEqual(store.speech.phase, .listening)
        XCTAssertTrue(capture?.isCapturing == true)
    }

    // MARK: B2: arming and the permission alert

    func testAuthorizationProbeRunsOffTheMainThread() async {
        let permission = await withCheckedContinuation { result in
            SpeechServices.readAuthorization({
                XCTAssertFalse(Thread.isMainThread)
                return .granted
            }) { status in
                XCTAssertTrue(Thread.isMainThread)
                result.resume(returning: status)
            }
        }
        XCTAssertEqual(permission, .granted)
    }

    func testADeferredCheckCannotAskOrRecordAfterAStartIsCancelled() async throws {
        var replies: [@MainActor (PermissionStatus) -> Void] = []
        store.speechServices.checkAuthorization = { replies.append($0) }
        store.speechServices.requestAccess = { XCTFail("Requested after cancellation"); return false }
        store.speechHoldBegan(from: first)
        XCTAssertEqual(store.speech.phase, .arming)
        store.speechHoldEnded(send: false)
        store.toggleSpeech(from: first)
        try XCTUnwrap(replies.first)(.granted)
        XCTAssertEqual(store.speech.phase, .arming)
        XCTAssertTrue(captures.isEmpty)
        keys[first] = false
        store.enforceSpeechOwner()
        XCTAssertEqual(store.speech.phase, .idle)
        keys[first] = true
        store.toggleSpeech(from: first)
        XCTAssertEqual(replies.count, 3)
        try XCTUnwrap(replies.dropFirst().first)(.notDetermined)
        await settle()
        XCTAssertEqual(store.speech.phase, .arming)
        XCTAssertTrue(captures.isEmpty)
        try XCTUnwrap(replies.last)(.granted)
        XCTAssertEqual(store.speech.phase, .listening)
        XCTAssertEqual(captures.count, 1)
    }

    func testCancellingBeforeTheRequestStartsDoesNotAskForAccess() async {
        authorized = false
        var requests = 0
        store.speechServices.requestAccess = {
            requests += 1
            return true
        }
        store.toggleSpeech(from: first)
        XCTAssertTrue(store.speechEscape())
        await settle()
        XCTAssertEqual(requests, 0)
        XCTAssertEqual(store.speech.phase, .idle)
        XCTAssertTrue(captures.isEmpty)
    }

    func testBeforeTheAlertOnlyAKeyOwnerCanAskAndDenialKeepsTheInputClosed() async {
        authorized = false
        var requests = 0
        store.speechServices.requestAccess = {
            requests += 1
            return false
        }
        store.toggleSpeech(from: first)
        keys[first] = false  // The focus notification has not arrived yet.
        await settle()
        XCTAssertEqual(requests, 0)
        XCTAssertEqual(store.speech.phase, .idle)

        keys[first] = true
        store.toggleSpeech(from: first)
        await settle()
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(store.speech.phase, .failed)
        XCTAssertEqual(store.notice?.message, SpeechControlWords.microphoneOff)
        XCTAssertTrue(captures.isEmpty)
    }

    func testManagedMicrophoneDoesNotOfferSettingsOrAskAgain() async {
        let reason = "Microphone access is restricted"
        store.speechServices.checkAuthorization = { $0(.unavailable(reason)) }
        store.speechServices.requestAccess = { XCTFail("Requested restricted access"); return false }
        store.recordMeeting(from: first)
        await settle()
        XCTAssertEqual(store.speech.failure, reason)
        XCTAssertEqual(store.notice?.message, reason)
        XCTAssertNil(store.notice?.primaryAction)
        store.speechServices.checkAuthorization = { $0(.denied) }
        store.refreshSpeechAccessMessage()
        XCTAssertNil(store.notice)
        store.toggleSpeech(from: first)
        await settle()
        XCTAssertEqual(store.notice?.message, SpeechControlWords.microphoneOff)
        XCTAssertNotNil(store.notice?.primaryAction)
        store.speechServices.checkAuthorization = { $0(.granted) }
        store.refreshSpeechAccessMessage()
        XCTAssertNil(store.notice)
        XCTAssertEqual(store.speech.phase, .idle)
        XCTAssertTrue(captures.isEmpty)
    }

    func testGrantOnReturnClearsTheOldDenialWithoutStartingOrAskingAgain() async {
        authorized = false
        var requests = 0
        store.speechServices.requestAccess = { requests += 1; return false }
        store.recordMeeting(from: first)
        await settle()
        XCTAssertEqual(store.speech.phase, .failed)
        XCTAssertEqual(store.notice?.message, SpeechControlWords.microphoneOff)
        store.speechServices.checkAuthorization = { $0(.denied) }
        store.refreshSpeechAccessMessage()
        XCTAssertEqual(store.speech.phase, .failed)
        store.speechServices.checkAuthorization = { $0(.granted) }
        store.refreshSpeechAccessMessage()
        XCTAssertEqual(store.speech.phase, .idle)
        XCTAssertNil(store.notice)
        XCTAssertTrue(captures.isEmpty)
        XCTAssertNil(store.meetingCapture)
        XCTAssertEqual(requests, 1)
    }

    func testLatePermissionCheckCannotClearANewerDenialOrAnUnrelatedNotice() async {
        authorized = false
        store.speechServices.requestAccess = { false }
        store.toggleSpeech(from: first)
        await settle()
        var replies: [@MainActor (PermissionStatus) -> Void] = []
        store.speechServices.checkAuthorization = { replies.append($0) }
        store.refreshSpeechAccessMessage()
        store.refreshSpeechAccessMessage()
        guard replies.count == 2 else { return XCTFail("Expected two read-only checks") }
        replies[1](.denied)
        replies[0](.granted)
        XCTAssertEqual(store.notice?.message, SpeechControlWords.microphoneOff)
        store.refreshSpeechAccessMessage()
        store.showNotice(VaporNotice(tone: .info, message: "Another update"))
        replies.last?(.granted)
        XCTAssertEqual(store.notice?.message, "Another update")
        XCTAssertEqual(store.speech.phase, .idle)
        XCTAssertTrue(captures.isEmpty)
    }

    func testRemovingTheOwnerDuringThePermissionAlertNeverOpensTheMicrophone() async {
        authorized = false
        store.toggleSpeech(from: first)
        XCTAssertEqual(store.speech.phase, .arming)
        await settle()
        unregister(first)
        XCTAssertEqual(store.speech.phase, .idle)
        accessRequest?.resume(returning: true)
        await settle()
        XCTAssertTrue(captures.isEmpty, "the grant opens nothing once the start is cancelled")
        XCTAssertFalse(store.isMicrophoneOpen)
    }

    func testAGrantWhileTheWindowIsNotKeyNeverOpensTheMicrophone() async {
        authorized = false
        store.toggleSpeech(from: first)
        await settle()
        // The alert takes the keyboard: arming waits.
        keys[first] = false
        store.enforceSpeechOwner()
        XCTAssertEqual(store.speech.phase, .arming)
        accessRequest?.resume(returning: true)
        await settle()
        XCTAssertTrue(captures.isEmpty, "the owner is checked again just before the input opens")
        XCTAssertEqual(store.speech.phase, .idle)
    }

    func testAGrantWithTheOwnerKeyOpensTheMicrophone() async {
        authorized = false
        store.toggleSpeech(from: first)
        await settle()
        accessRequest?.resume(returning: true)
        await settle()
        XCTAssertEqual(store.speech.phase, .listening)
        XCTAssertTrue(store.isMicrophoneOpen)
    }

    func testAStartWithNoKeyOwnerNeverOpensTheMicrophone() {
        keys[first] = false
        store.toggleSpeech(from: first)
        XCTAssertTrue(captures.isEmpty)
        XCTAssertEqual(store.speech.phase, .idle)
    }

    func testAGrantAfterTheWindowLostTheKeyboardLeavesAHintUntilTheNextStart() async {
        authorized = false
        store.toggleSpeech(from: first)
        await settle()
        keys[first] = false
        store.enforceSpeechOwner()
        accessRequest?.resume(returning: true)
        await settle()
        XCTAssertTrue(captures.isEmpty, "the owner check still refuses")
        XCTAssertEqual(store.speech.phase, .idle)
        XCTAssertEqual(store.speechHint, SpeechControlWords.accessGranted)
        keys[first] = true
        authorized = true
        store.toggleSpeech(from: first)
        XCTAssertEqual(store.speech.phase, .listening)
        XCTAssertNil(store.speechHint, "the next start clears it")
    }

    // MARK: VoiceOver hears the start before the input opens

    func testWithVoiceOverTheStartSoundFinishesBeforeTheInputOpens() {
        var cue: (@MainActor () -> Void)?
        store.speechServices.isVoiceOverRunning = { true }
        store.speechServices.playStartCue = { cue = $0 }
        store.toggleSpeech(from: first)
        XCTAssertNotNil(cue)
        XCTAssertTrue(captures.isEmpty, "nothing records while the sound plays")
        XCTAssertEqual(store.speech.phase, .arming)
        cue?()
        XCTAssertEqual(store.speech.phase, .listening)
        XCTAssertEqual(captures.count, 1)
    }

    func testTheOwnerIsCheckedAgainWhenTheStartSoundEnds() {
        var cue: (@MainActor () -> Void)?
        store.speechServices.isVoiceOverRunning = { true }
        store.speechServices.playStartCue = { cue = $0 }
        store.toggleSpeech(from: first)
        keys[first] = false
        cue?()
        XCTAssertTrue(captures.isEmpty)
        XCTAssertEqual(store.speech.phase, .idle)
    }

    func testAStartSoundWhoseFinishNeverArrivesOpensAfterTheFallbackOnce() async throws {
        var cue: (@MainActor () -> Void)?
        store.speechServices.isVoiceOverRunning = { true }
        store.speechServices.playStartCue = { cue = $0 }
        store.toggleSpeech(from: first)
        XCTAssertEqual(store.speech.phase, .arming)
        try await clock.waitForSleepers()
        await clock.advance(by: .milliseconds(1_999))
        XCTAssertEqual(store.speech.phase, .arming, "the fallback is 2 s")
        XCTAssertTrue(captures.isEmpty)
        await clock.advance(by: .milliseconds(1))
        XCTAssertEqual(store.speech.phase, .listening, "the start does not hang in Starting")
        XCTAssertEqual(captures.count, 1)
        cue?()
        XCTAssertEqual(captures.count, 1, "a late finish does nothing")
    }

    // MARK: A window just ordered in

    func testAWindowThatComesOnScreenShortlyAfterTheShortcutOpens() async throws {
        onScreen[first] = false
        store.toggleSpeech(from: first)
        XCTAssertEqual(store.speech.phase, .arming, "stays in Starting while it re-checks")
        XCTAssertTrue(captures.isEmpty, "never opens without the full check")
        try await clock.waitForSleepers()
        await clock.advance(by: .milliseconds(30))
        await clock.advance(by: .milliseconds(30))
        XCTAssertEqual(store.speech.phase, .arming)
        XCTAssertTrue(captures.isEmpty)
        onScreen[first] = true
        await clock.advance(by: .milliseconds(30))
        XCTAssertEqual(store.speech.phase, .listening)
        XCTAssertEqual(captures.count, 1)
    }

    func testAWindowThatNeverComesOnScreenReturnsToIdleWithAReason() async throws {
        onScreen[first] = false
        store.toggleSpeech(from: first)
        try await clock.waitForSleepers()
        for _ in 0..<9 { await clock.advance(by: .milliseconds(30)) }
        XCTAssertEqual(store.speech.phase, .arming, "still checking before 300 ms")
        await clock.advance(by: .milliseconds(30))
        XCTAssertTrue(captures.isEmpty)
        XCTAssertEqual(store.speech.phase, .idle)
        XCTAssertEqual(store.speechHint, SpeechControlWords.windowNotShown)
    }

    func testALateWakeUpStillLooksAtTheWindowBeforeGivingUp() async throws {
        onScreen[first] = false
        store.toggleSpeech(from: first)
        try await clock.waitForSleepers()
        onScreen[first] = true
        // One wake-up long after the limit, as on a busy machine.
        await clock.advance(by: .seconds(5))
        XCTAssertEqual(store.speech.phase, .listening)
        XCTAssertEqual(captures.count, 1)
    }

    func testEscapeCancelsAStartWaitingForTheWindow() async throws {
        onScreen[first] = false
        store.toggleSpeech(from: first)
        try await clock.waitForSleepers()
        XCTAssertTrue(store.speechEscape())
        onScreen[first] = true
        await clock.advance(by: .milliseconds(30))
        XCTAssertTrue(captures.isEmpty)
        XCTAssertEqual(store.speech.phase, .idle)
        XCTAssertEqual(clock.sleeperCount, 0, "the re-check stopped")
    }

    func testKeyLossCancelsAStartWaitingForTheWindow() async throws {
        onScreen[first] = false
        store.toggleSpeech(from: first)
        try await clock.waitForSleepers()
        keys[first] = false
        store.enforceSpeechOwner()
        onScreen[first] = true
        keys[first] = true
        await clock.advance(by: .milliseconds(30))
        XCTAssertTrue(captures.isEmpty)
        XCTAssertEqual(store.speech.phase, .idle)
        XCTAssertEqual(clock.sleeperCount, 0, "the re-check stopped")
    }

    // MARK: The menu bar mark follows the input

    func testTheMarkStaysUntilTheInputIsReleased() async {
        var marks: [Bool] = []
        store.onMicrophoneOpenChange = { marks.append($0) }
        startListening()
        capture?.holdsInputAfterFinish = true
        XCTAssertTrue(store.speechEscape())
        XCTAssertEqual(store.speech.phase, .processing)
        XCTAssertTrue(store.isMicrophoneOpen, "the control paused, but the input is still held")
        capture?.releaseInput()
        await settle()
        XCTAssertFalse(store.isMicrophoneOpen)
        XCTAssertEqual(marks, [true, false])
    }

    /// In every shipped build push-to-talk captures in the app, as before the speech service:
    /// a start uses the store's own capture and makes no connection to the service.
    func testPushToTalkStaysInTheAppWithTheShippedSwitch() {
        var connections = 0
        store.speechServiceLink = SpeechServiceLink(switch: .off, build: "1") { _, _ in
            connections += 1
            fatalError("no connection is made with the switch off")
        }
        startListening()
        XCTAssertEqual(captures.count, 1, "the in-app capture runs")
        XCTAssertEqual(connections, 0)
        XCTAssertEqual(store.speechServiceLink.status, .idle)
    }

    /// With the switch on, a press goes to the speech service and only there: the in-app
    /// capture is never made, and a service that cannot be reached fails the press visibly.
    func testWithTheSwitchOnAPressUsesTheServiceAndNeverTheApp() {
        store.speechServiceLink = SpeechServiceLink(switch: .onForTesting, build: "1") { _, _ in UnstartableConnection() }
        store.toggleSpeech(from: first)
        XCTAssertEqual(captures.count, 0, "no in-app capture, and no fallback to one")
        XCTAssertNotEqual(store.speech.phase, .listening)
        XCTAssertEqual(store.notice?.message, ServiceSpeechCapture.Failure.unreachable.message)
    }

    /// An unbundled run has no build number: the press fails, saying so, and nothing connects.
    func testAnEmptyBuildFailsThePressVisibly() {
        var connections = 0
        store.speechServiceLink = SpeechServiceLink(switch: .onForTesting, build: "") { _, _ in
            connections += 1
            return UnstartableConnection()
        }
        store.toggleSpeech(from: first)
        XCTAssertEqual(connections, 0)
        XCTAssertEqual(captures.count, 0)
        XCTAssertEqual(store.notice?.message, ServiceSpeechCapture.Failure.noBuild.message)
    }

    /// Updates wait while dictation would lose words; the store says when that starts and ends.
    func testTheStoreReportsDictationHoldingARelaunch() async {
        var holds: [Bool] = []
        store.onDictationHoldChange = { holds.append($0) }
        startListening()
        XCTAssertEqual(holds, [true])
        capture?.loseInput()
        await settle()
        XCTAssertEqual(holds, [true, false])
    }

    /// A held relaunch is let go only once the dictated words are in the draft: never inside
    /// the change that finished the recording, before its words were inserted.
    func testAHeldRelaunchIsLetGoOnlyAfterTheWordsAreIn() async {
        var inserted = false
        var releases: [(inserted: Bool, pending: SpeechInsertionRequest?)] = []
        store.onDictationHoldChange = { [unowned self] holds in
            if !holds { releases.append((inserted, store.speechInsertion)) }
        }
        startListening()
        capture?.say("keep these words")
        store.finishSpeech()
        await settle()
        XCTAssertEqual(store.speech.phase, .idle)
        XCTAssertTrue(releases.isEmpty, "finished, but the words are not in the draft yet")
        guard let request = store.speechInsertion else { return XCTFail("no insertion") }
        XCTAssertEqual(request.text, "keep these words")
        store.speechApplied(request.id)
        inserted = true
        store.speechInserted(request.id)
        XCTAssertEqual(releases.count, 1)
        XCTAssertEqual(releases.first?.inserted, true)
        XCTAssertNil(releases.first?.pending ?? nil)
    }

    /// A paused dictation does not hold a relaunch once its words are in.
    func testAPausedDictationDoesNotHoldARelaunch() async {
        var holds: [Bool] = []
        store.onDictationHoldChange = { holds.append($0) }
        startListening()
        capture?.say("so far")
        XCTAssertTrue(store.speechEscape())
        await settle()
        XCTAssertEqual(store.speech.phase, .paused)
        XCTAssertEqual(holds, [true], "the words are not in yet")
        guard let request = store.speechInsertion else { return XCTFail("no insertion") }
        store.speechApplied(request.id)
        store.speechInserted(request.id)
        XCTAssertEqual(store.speech.phase, .paused)
        XCTAssertFalse(store.dictationHoldsRelaunch)
        XCTAssertEqual(holds, [true, false])
    }

    /// Before an update relaunches, the draft and words the composer has not taken are kept,
    /// and the next store puts them back in the composer once.
    func testTheDraftAndUntakenWordsSurviveTheRelaunch() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("relaunch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let draftURL = folder.appendingPathComponent(RelaunchDraft.fileName)
        let environment = ["VAPOR_DAEMON_URL": "http://127.0.0.1:1", "VAPOR_MAC_LOG_PATH": "/dev/null"]
        let written = Date(timeIntervalSince1970: 1_800_000_000)
        let first = PoolStore(environment: environment, allowConnections: false, relaunchDraftURL: draftURL, appBuild: "7")
        first.dispatchPrompt = "typed"
        first.keepDraftForRelaunch(now: written)
        XCTAssertEqual(PoolStore(environment: environment, allowConnections: false, relaunchDraftURL: draftURL, appBuild: "8",
                                 launchedAt: written.addingTimeInterval(30)).dispatchPrompt, "typed")
        XCTAssertEqual(PoolStore(environment: environment, allowConnections: false, relaunchDraftURL: draftURL, appBuild: "8",
                                 launchedAt: written.addingTimeInterval(30)).dispatchPrompt, "", "the kept draft comes back once")
        first.keepDraftForRelaunch(now: written)
        XCTAssertEqual(PoolStore(environment: environment, allowConnections: false, relaunchDraftURL: draftURL, appBuild: "7",
                                 launchedAt: written.addingTimeInterval(30)).dispatchPrompt, "typed",
                       "an install that failed relaunches the same build, and the words still come back")
        first.keepDraftForRelaunch(now: written)
        XCTAssertEqual(PoolStore(environment: environment, allowConnections: false, relaunchDraftURL: draftURL, appBuild: "8",
                                 launchedAt: written.addingTimeInterval(11 * 60)).dispatchPrompt, "", "a draft older than ten minutes is not")
        XCTAssertFalse(FileManager.default.fileExists(atPath: draftURL.path))

        store = PoolStore(environment: environment, allowConnections: false, relaunchDraftURL: draftURL, appBuild: "7")
        store.state.connection = .connected(hasInitialSnapshot: true)
        store.speechServices = SpeechServices(
            makeCapture: { [unowned self] _ in
                let capture = FakeSpeechCapture()
                self.captures.append(capture)
                return capture
            },
            modelAvailable: { true }, checkAuthorization: { $0(.granted) }, requestAccess: { true })
        store.speechServices.clock = clock.speechClock
        register(self.first)
        store.dispatchPrompt = "typed"
        startListening()
        capture?.say("and spoken")
        XCTAssertTrue(store.speechEscape())
        await settle()
        XCTAssertNotNil(store.speechInsertion, "the composer has not taken the words")
        store.keepDraftForRelaunch(now: written)
        XCTAssertEqual(RelaunchDraft.take(from: draftURL, build: "8", now: written),
                       .restored(SpeechInsertion.appended("and spoken", to: "typed"), buildChanged: true))
    }

    func testALostInputFailsTheControlAndTurnsTheMarkOff() async {
        startListening()
        capture?.loseInput()
        await settle()
        XCTAssertEqual(store.speech.phase, .failed)
        XCTAssertEqual(store.speech.failure, SpeechControlWords.microphoneStopped)
        XCTAssertFalse(store.isMicrophoneOpen)
    }

    // MARK: Never lose words

    func testASecondHoldCannotAcknowledgeAnUninsertedRecording() async throws {
        var holds = [Bool]()
        store.onDictationHoldChange = { holds.append($0) }
        register(second)
        startListening()
        let prior = try XCTUnwrap(capture)
        prior.say("First")
        store.finishSpeech()
        await settle()
        let request = try XCTUnwrap(store.speechInsertion)
        XCTAssertEqual(prior.deliveries, 0)
        store.speechHoldBegan(from: second)
        XCTAssertEqual(holds, [true], "a relaunch must not slip between the two takes")
        XCTAssertEqual(store.dispatchPrompt, "First")
        XCTAssertEqual(prior.deliveries, 1)
        XCTAssertNil(store.speechInsertion)
        capture?.say("Second")
        store.speechHoldEnded(send: false)
        await settle()
        unregister(first)
        store.speechApplied(request.id)
        store.speechInserted(request.id)
        XCTAssertEqual(store.dispatchPrompt, "First Second")
        XCTAssertEqual(store.currentDraft.transcripts.count, 2)
        XCTAssertEqual(holds, [true, false])
        XCTAssertEqual(prior.deliveries, 1)
        XCTAssertEqual(capture?.deliveries, 1)
        XCTAssertTrue(DispatchBar.canDispatch(store))
    }

    func testUnregisteringTheOldComposerAfterFocusMovesSettlesItsPendingWords() async throws {
        register(second)
        startListening()
        capture?.say("Keep this")
        store.finishSpeech()
        await settle()
        let request = try XCTUnwrap(store.speechInsertion)
        store.speechComposerFocused(second)
        unregister(first)
        XCTAssertNil(store.speechInsertion)
        XCTAssertEqual(store.speechComposerID, second)
        XCTAssertEqual(store.dispatchPrompt, "Keep this")
        XCTAssertEqual(capture?.deliveries, 1)
        XCTAssertTrue(DispatchBar.canDispatch(store))
        store.speechInserted(request.id)
        XCTAssertEqual(capture?.deliveries, 1)
    }

    func testResumingInAnotherEditorDoesNotSendNewWordsToTheOldCaret() async throws {
        register(second)
        startListening()
        let prior = try XCTUnwrap(capture)
        prior.say("First")
        XCTAssertTrue(store.speechEscape())
        await settle()
        XCTAssertEqual(store.speechInsertion?.composer, first)
        store.toggleSpeech(from: second)
        XCTAssertEqual(store.dispatchPrompt, "First")
        XCTAssertEqual(prior.deliveries, 1)
        capture?.say("Second")
        store.finishSpeech()
        await settle()
        XCTAssertEqual(store.speechInsertion?.composer, second)
        XCTAssertEqual(store.speechInsertion?.text, "Second")
        XCTAssertEqual(capture?.deliveries, 0)
        unregister(second)
        XCTAssertEqual(store.dispatchPrompt, "First Second")
        XCTAssertEqual(capture?.deliveries, 1)
    }

    // spec[verify writing.send.draft-only]
    func testSendWhileListeningDoesNotIncludeEditsMadeDuringRecognition() async throws {
        store.state.selectedHostId = "first"
        startListening()
        capture?.say("First")
        store.sendPrompt(showing: store.promptRoute, document: store.currentDraft.editorState.documentID)
        store.dispatchPrompt = "private note"
        await settle()
        let request = try XCTUnwrap(store.speechInsertion)
        store.currentDraft.appendSpeech(request.text, id: request.id)
        store.speechApplied(request.id)
        store.speechInserted(request.id)
        XCTAssertEqual(store.notice?.message, "The draft changed. Review it before sending.")
        XCTAssertFalse(store.dictationHoldsRelaunch)
        XCTAssertEqual(capture?.deliveries, 0)
        XCTAssertTrue(store.pendingDispatches.unsettled.isEmpty)
        XCTAssertEqual(store.dispatchPrompt, "private note First")
    }

    func testSendOnHoldReleaseExcludesAttachmentsAddedDuringRecognition() async {
        let file = ComposerAttachment(kind: .image, path: "/tmp/prompt.png", displayName: "Later")
        store.speechHoldBegan(from: first)
        capture?.say("First")
        store.speechHoldEnded(send: true)
        store.composerAttachments = [file]
        await settle()
        XCTAssertEqual(store.notice?.message, "The draft changed. Review it before sending.")
        XCTAssertEqual(capture?.deliveries, 0)
        XCTAssertTrue(store.pendingDispatches.unsettled.isEmpty)
        XCTAssertEqual(store.dispatchPrompt, "First")
        XCTAssertEqual(store.composerAttachments, [file])
    }

    // spec[verify writing.send.draft-only]
    func testSendOnHoldReleaseDoesNotSwitchModelsDuringRecognition() async {
        store.state.selectedHostId = "first"
        store.speechHoldBegan(from: first)
        capture?.say("First")
        store.modelPreference = .init(choice: .opus)
        store.speechHoldEnded(send: true)
        store.modelPreference = .init(choice: .sol)
        await settle()
        XCTAssertEqual(store.notice?.message, "The model changed. Review the draft before sending.")
        XCTAssertTrue(store.pendingDispatches.unsettled.isEmpty)
        XCTAssertEqual(store.dispatchPrompt, "First")
        XCTAssertEqual(store.modelPreference.choice, .sol)
    }

    func testChangingTheTargetedProviderAfterInsertionKeepsTheDraftLocal() async throws {
        store.state.selectedHostId = "first"
        startListening()
        capture?.say("First")
        store.selectedProvider = .claude
        store.sendPrompt(showing: store.promptRoute, document: store.currentDraft.editorState.documentID)
        await settle()
        let request = try XCTUnwrap(store.speechInsertion)
        store.currentDraft.appendSpeech(request.text, id: request.id)
        store.speechApplied(request.id)
        store.speechInserted(request.id)
        store.selectedProvider = .codex
        await settle()
        XCTAssertEqual(store.notice?.message, "The model changed. Review the draft before sending.")
        XCTAssertTrue(store.pendingDispatches.unsettled.isEmpty)
        XCTAssertEqual(store.dispatchPrompt, "First")
        XCTAssertEqual(store.selectedProvider, .codex)
    }

    func testAQueuedSendDoesNotPickUpANewerEdit() async throws {
        store.state.selectedHostId = "first"
        startListening()
        capture?.say("First")
        store.sendPrompt(showing: store.promptRoute, document: store.currentDraft.editorState.documentID)
        await settle()
        let request = try XCTUnwrap(store.speechInsertion)
        store.currentDraft.appendSpeech(request.text, id: request.id)
        store.speechApplied(request.id)
        store.speechInserted(request.id)
        store.dispatchPrompt += " private note"
        await settle()
        XCTAssertEqual(store.notice?.message, "The draft changed. Review it before sending.")
        XCTAssertEqual(capture?.deliveries, 0)
        XCTAssertTrue(store.pendingDispatches.unsettled.isEmpty)
        XCTAssertEqual(store.dispatchPrompt, "First private note")
    }

    func testAPendingInsertionIsMergedNotReplaced() async {
        startListening()
        capture?.say("first part")
        _ = store.speechEscape()
        await settle()
        XCTAssertEqual(store.speechInsertion?.text, "first part")
        store.toggleSpeech(from: first)
        capture?.say("second part")
        _ = store.speechEscape()
        await settle()
        XCTAssertEqual(store.speechInsertion?.text, "first part second part")
    }

    func testWordsAppliedBeforeTheComposerWentAreNotAppendedAgain() async {
        startListening()
        capture?.say("only once")
        _ = store.speechEscape()
        await settle()
        guard let request = store.speechInsertion else { return XCTFail("no insertion") }
        store.speechApplied(request.id)
        unregister(first)
        await settle()
        store.speechInserted(request.id)
        store.speechInserted(request.id)
        XCTAssertEqual(store.dispatchPrompt, "", "the composer already put the words in")
        XCTAssertNil(store.speechInsertion)
    }

    func testANewTranscriptDoesNotRepeatAppliedWords() async {
        startListening()
        capture?.say("first")
        _ = store.speechEscape()
        await settle()
        guard let request = store.speechInsertion else { return XCTFail("no insertion") }
        store.speechApplied(request.id)
        store.toggleSpeech(from: first)
        capture?.say("second")
        _ = store.speechEscape()
        await settle()
        XCTAssertEqual(store.speechInsertion?.text, "second")
    }

    func testDispatchCannotSkipThePendingSpokenPartOfAPrompt() async throws {
        store.dispatchPrompt = "typed"
        startListening()
        capture?.say("and spoken")
        XCTAssertTrue(store.speechEscape())
        await settle()
        let pending = try XCTUnwrap(store.speechInsertion)
        XCTAssertFalse(DispatchBar.canDispatch(store))
        await store.dispatchTask()
        XCTAssertTrue(store.pendingDispatches.unsettled.isEmpty)
        XCTAssertEqual(store.dispatchPrompt, "typed")
        store.currentDraft.appendSpeech(pending.text, id: pending.id)
        store.speechApplied(pending.id)
        store.speechInserted(pending.id)
        XCTAssertTrue(DispatchBar.canDispatch(store))
        XCTAssertEqual(store.dispatchPrompt, "typed and spoken")
    }

    func testDestinationChangeAfterRecognitionKeepsAudioAndCancelsThePendingSend() async throws {
        store.state.selectedHostId = "first"
        startListening()
        capture?.say("Private draft")
        store.sendPrompt(showing: store.promptRoute, document: store.currentDraft.editorState.documentID)
        await settle()
        let pending = try XCTUnwrap(store.speechInsertion)
        store.state.selectedHostId = "second"
        store.currentDraft.appendSpeech(pending.text, id: pending.id)
        store.speechApplied(pending.id)
        store.speechInserted(pending.id)
        XCTAssertEqual(capture?.deliveries, 0)
        XCTAssertFalse(store.dictationHoldsRelaunch)
        await settle()
        XCTAssertTrue(store.pendingDispatches.unsettled.isEmpty)
        XCTAssertEqual(store.dispatchPrompt, "Private draft")
    }

    func testAutoSelectedHostChangeBeforeQueuedSendRunsKeepsThePromptLocal() async throws {
        func host(_ name: String) -> HostSummary {
            HostSummary(hostId: name, name: name, online: true, lastSeenSecs: 1, projectCount: 1, activeTasks: 0)
        }
        store.state.hosts = [host("first")]
        startListening()
        capture?.say("Private draft")
        store.sendPrompt(showing: store.promptRoute, document: store.currentDraft.editorState.documentID)
        await settle()
        let pending = try XCTUnwrap(store.speechInsertion)
        store.currentDraft.appendSpeech(pending.text, id: pending.id)
        store.speechApplied(pending.id)
        store.speechInserted(pending.id)
        store.state.hosts = [host("second")]
        await settle()
        XCTAssertEqual(capture?.deliveries, 0)
        XCTAssertTrue(store.pendingDispatches.unsettled.isEmpty)
        XCTAssertEqual(store.dispatchPrompt, "Private draft")
    }

    func testCompositionHoldsQuitAndRelaunchUntilTheLastHeldWordsReachTheDraft() async throws {
        var holds = [Bool]()
        store.onDictationHoldChange = { holds.append($0) }
        let editor = UUID()
        store.currentDraft.compositionChanged(editor, active: true)
        store.speechHoldBegan(from: first)
        capture?.say("dictated")
        store.speechHoldEnded(send: false)
        await settle()
        XCTAssertTrue(store.currentDraft.hasUndeliveredSpeech)
        XCTAssertFalse(store.canEditFailedDispatch)
        XCTAssertTrue(store.dictationHoldsRelaunch)
        let quitting = store.finishSpeechForQuit()
        XCTAssertNotNil(quitting)
        let allowed = await quitting?.value
        XCTAssertEqual(allowed, false)
        store.currentDraft.compositionChanged(editor, active: false)
        await settle()
        XCTAssertEqual(store.dispatchPrompt, "dictated")
        XCTAssertEqual(holds, [true, false])
        XCTAssertFalse(store.dictationHoldsRelaunch)
        XCTAssertEqual(capture?.deliveries, 1)
    }

    func testMarkedTextInAnotherEditorPreventsSendingAnOlderDraft() async {
        store.dispatchPrompt = "First"
        store.sendPrompt(showing: store.promptRoute, document: store.currentDraft.editorState.documentID)
        store.currentDraft.compositionChanged(second, active: true)
        XCTAssertFalse(DispatchBar.canDispatch(store))
        await settle()
        XCTAssertEqual(store.notice?.message, "The draft changed. Review it before sending.")
        XCTAssertTrue(store.pendingDispatches.unsettled.isEmpty)
        store.currentDraft.compositionChanged(second, active: false)
        XCTAssertTrue(DispatchBar.canDispatch(store))
        XCTAssertEqual(store.dispatchPrompt, "First")
    }

    func testDraftRecoveryWaitsForTheRecordingAndItsUnappliedWords() async throws {
        store.currentDraft.edit(text: "Earlier prompt")
        store.currentDraft.edit(text: "")
        XCTAssertTrue(store.currentDraft.hasClearedDraft)
        XCTAssertTrue(DispatchBar.canRecoverDraft(store))
        startListening()
        store.setBackgroundRecording(true)
        XCTAssertFalse(DispatchBar.canRecoverDraft(store))
        capture?.say("meeting")
        XCTAssertTrue(store.speechEscape())
        await settle()
        let insertion = try XCTUnwrap(store.speechInsertion)
        XCTAssertFalse(DispatchBar.canRecoverDraft(store))
        store.currentDraft.appendSpeech(insertion.text, id: insertion.id)
        store.speechApplied(insertion.id)
        store.speechInserted(insertion.id)
        XCTAssertTrue(DispatchBar.canRecoverDraft(store))
    }

    func testSummaryHoldsDispatchButNotAnotherRecording() async throws {
        let original = UUID()
        let draft = store.currentDraft
        draft.edit(text: "private meeting notes", dictation: original)
        XCTAssertTrue(DispatchBar.canDispatch(store))
        let (wait, signal) = AsyncStream<Void>.makeStream()
        defer { signal.finish() }
        let job = try XCTUnwrap(draft.transform(original, with: .summarize) { _, _ in
            for await _ in wait { break }
            return "Summary."
        })
        XCTAssertFalse(DispatchBar.canDispatch(store))
        XCTAssertFalse(DispatchBar.canRecoverDraft(store))
        await store.dispatchTask()
        XCTAssertEqual(store.dispatchPrompt, "private meeting notes")
        startListening()
        XCTAssertEqual(store.speech.phase, .listening)
        _ = store.speechEscape()
        await settle()
        XCTAssertFalse(DispatchBar.canDispatch(store))
        signal.finish()
        await job.value
        XCTAssertEqual(store.dispatchPrompt, "Summary.")
        XCTAssertTrue(DispatchBar.canDispatch(store))
        XCTAssertTrue(DispatchBar.canRecoverDraft(store))
    }

    func testSendingWhileListeningWithNothingSaidSaysWhy() async {
        startListening()
        store.sendPrompt(showing: store.promptRoute, document: store.currentDraft.editorState.documentID)
        await settle()
        XCTAssertEqual(store.notice?.message, SpeechControlWords.nothingToSend)
        XCTAssertEqual(store.speech.phase, .idle)
    }

    func testAHostChangeKeepsTheTextAndTheRecording() async {
        startListening()
        capture?.say("still here")
        store.state.selectedHostId = "another-host"
        _ = store.speechEscape()
        await settle()
        XCTAssertEqual(capture?.keptRecoveryFile, true)
        XCTAssertEqual(store.speechInsertion?.text, "still here")
    }

    func testResumingInAnotherComposerPausesInsertsThenStartsThere() async {
        register(second)
        startListening()
        capture?.say("for the first")
        store.toggleSpeech(from: second)
        await settle()
        let request = store.speechInsertion
        XCTAssertEqual(request?.composer, first, "the words go where they were spoken")
        if let request { store.speechInserted(request.id) }
        await settle()
        XCTAssertEqual(store.speechComposerID, second)
        XCTAssertEqual(store.speech.phase, .listening)
        XCTAssertEqual(captures.count, 2)
    }

    func testPauseInAnotherComposerCannotRestartBackgroundRecording() async {
        register(second)
        startListening()
        store.setBackgroundRecording(true)
        capture?.say("meeting notes")
        store.toggleSpeech(from: second)
        await settle()
        XCTAssertFalse(store.isMicrophoneOpen)
        XCTAssertEqual(store.speechInsertion?.composer, first)
        if let request = store.speechInsertion { store.speechInserted(request.id) }
        await settle()
        XCTAssertEqual(store.speech.phase, .paused)
        XCTAssertFalse(store.isMicrophoneOpen)
        XCTAssertEqual(captures.count, 1)
    }

    func testQuitWaitsForTheLastWordsAndNeverRestartsTheInput() async throws {
        store.dispatchPrompt = "Review"
        startListening()
        store.setBackgroundRecording(true)
        capture?.say("the entire meeting")
        let closing = try XCTUnwrap(store.finishSpeechForQuit())
        XCTAssertFalse(store.isMicrophoneOpen)
        let saved = await closing.value
        XCTAssertTrue(saved)
        XCTAssertEqual(capture?.deliveries, 1)
        XCTAssertEqual(store.dispatchPrompt, "Review the entire meeting")
        XCTAssertEqual(store.currentDraft.transcripts.count, 1)
        XCTAssertNil(store.speechInsertion)
        XCTAssertFalse(store.dictationHoldsRelaunch)
        XCTAssertEqual(captures.count, 1)
    }

    func testOnlyTheAppliedRecordingCanReleaseItsRecoveryAudio() async throws {
        startListening()
        capture?.say("keep these words")
        store.toggleSpeech(from: first)
        await settle()
        let request = try XCTUnwrap(store.speechInsertion)
        XCTAssertEqual(capture?.deliveries, 0)
        store.speechInserted(UUID())
        XCTAssertEqual(capture?.deliveries, 0)
        store.dispatchPrompt = request.text
        store.speechApplied(request.id)
        store.speechInserted(request.id)
        store.speechInserted(request.id)
        XCTAssertEqual(capture?.deliveries, 1)
    }

    func testQuitWhileRecognitionIsFinishingDeliversExactlyOnce() async throws {
        register(second)
        startListening()
        capture?.holdsInputAfterFinish = true
        capture?.say("last words")
        store.toggleSpeech(from: second)
        await settle()
        let closing = try XCTUnwrap(store.finishSpeechForQuit())
        capture?.releaseInput()
        let saved = await closing.value
        XCTAssertTrue(saved)
        XCTAssertEqual(store.dispatchPrompt, "last words")
        XCTAssertEqual(captures.count, 1)
        XCTAssertNil(store.finishSpeechForQuit())
    }

    func testHoldKeepsEditsBetweenConfirmedSpeechSegmentsAndAtRelease() async {
        store.dispatchPrompt = "  Draft\n"
        store.speechHoldBegan(from: first)
        capture?.say("spoken")
        store.dispatchPrompt += " (my edit)"
        capture?.say("later")
        XCTAssertEqual(store.dispatchPrompt, "  Draft\nspoken (my edit) later")
        store.dispatchPrompt += "!"
        store.speechHoldEnded(send: false)
        await settle()
        XCTAssertEqual(store.dispatchPrompt, "  Draft\nspoken (my edit) later!")
    }

    func testHoldToTalkInsertsWordsLive() async {
        store.dispatchPrompt = "Draft"
        store.speechHoldBegan(from: first)
        XCTAssertEqual(store.speech.phase, .listening)
        capture?.say("spoken live")
        XCTAssertEqual(store.dispatchPrompt, "Draft spoken live", "hold puts words in as they come")
        store.speechHoldEnded(send: false)
        await settle()
        XCTAssertEqual(store.dispatchPrompt, "Draft spoken live")
        XCTAssertEqual(store.speech.phase, .idle)
    }
}

@MainActor
final class FakeSpeechCapture: SpeechCapture {
    private(set) var isCapturing = false
    var levels: [Float] = []
    var onTranscript: ((String, String) -> Void)?
    var onCaptureLost: (() -> Void)?
    var onCapturingChange: (() -> Void)?
    var holdsInputAfterFinish = false
    private(set) var keptRecoveryFile: Bool?
    private(set) var deliveries = 0
    var afterDraftSave: (@MainActor () -> Void)? {
        { [weak self] in self?.deliveries += 1 }
    }
    private var committed = ""
    private var release: CheckedContinuation<Void, Never>?

    func start() throws {
        isCapturing = true
        committed = ""
    }

    func stop() {
        // A real device can hold the input a moment longer; the mark waits for it.
        guard !holdsInputAfterFinish, isCapturing else { return }
        isCapturing = false
        onCapturingChange?()
    }

    func say(_ words: String) {
        committed = SpeechInsertion.merged(committed, words)
        onTranscript?(committed, "")
    }

    func loseInput() {
        onCaptureLost?()
    }

    func releaseInput() {
        isCapturing = false
        onCapturingChange?()
        release?.resume()
        release = nil
    }

    func finish(keepRecoveryFile: Bool) async -> (text: String, error: String?) {
        keptRecoveryFile = keepRecoveryFile
        if holdsInputAfterFinish, isCapturing {
            await withCheckedContinuation { release = $0 }
        }
        let text = committed
        committed = ""
        return (text, nil)
    }
}

/// A clock for the store's timed waits that moves only when a test advances it.
@MainActor
final class ManualSpeechClock {
    private var now: Duration = .zero
    private var sleepers: [(deadline: Duration, wake: CheckedContinuation<Void, Never>)] = []

    var sleeperCount: Int { sleepers.count }

    struct NoTimedWait: Error {}

    var speechClock: SpeechClock {
        SpeechClock(
            now: { [unowned self] in self.now },
            sleep: { [unowned self] duration in
                let deadline = self.now + duration
                await withCheckedContinuation { self.sleepers.append((deadline, $0)) }
            }
        )
    }

    /// Lets queued main-actor work run until a wait is registered. Counts turns, not time.
    func waitForSleepers(_ count: Int = 1) async throws {
        for _ in 0..<10_000 where sleepers.count < count { await Task.yield() }
        guard sleepers.count >= count else { throw NoTimedWait() }
    }

    /// Moves time on, wakes every wait that is due, earliest deadline first, and lets the
    /// woken work run up to its next wait.
    func advance(by duration: Duration) async {
        now += duration
        let due = sleepers.filter { $0.deadline <= now }.sorted { $0.deadline < $1.deadline }
        sleepers.removeAll { $0.deadline <= now }
        for sleeper in due { sleeper.wake.resume() }
        for _ in 0..<200 { await Task.yield() }
    }

    func releaseAll() {
        let all = sleepers
        sleepers.removeAll()
        for sleeper in all { sleeper.wake.resume() }
    }
}

/// A connection to the speech service that cannot start.
private final class UnstartableConnection: SpeechServiceConnection {
    func start() -> Bool { false }
    func send(_ request: SpeechAppRequest) {}
    func cancel() {}
    func sayGoodbye(request: Int) -> Bool { false }
}
