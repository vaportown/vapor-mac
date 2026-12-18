// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation
import Sparkle

/// Updates wait while dictation would lose words or an offline chat is open.
/// Sparkle installs an update by relaunching
/// the app, and a relaunch ends a recording that is listening or still turning its last words
/// into text, and loses words not yet in the draft. So the relaunch the person asked for waits
/// until the store says dictation has let go: listening, working, inserting, and the send that
/// follows a spoken send are over. A paused dictation does not hold it: its words are in the
/// draft, and the draft is kept across the relaunch (`beforeRelaunch`).
///
/// The wait is bounded. After `holdLimit` the person is asked again, never relaunched under
/// them. Sparkle also installs a downloaded update when the app quits, without asking this
/// gate, so a relaunch that keeps waiting delays the update at most until the next quit.
@MainActor
final class UpdateRecordingGate {
    static let holdLimit: TimeInterval = 30 * 60
    static let heldMessage = "Vapor will relaunch when dictation finishes."
    static let askAgainMessage = "Dictation has kept the update waiting for 30 minutes. Relaunch Vapor now to finish it?"
    static let chatMessage = "Update paused. Relaunching clears your offline chat, draft and Undo history. Saved edits stay on disk."
    static let combinedMessage = "Relaunching stops dictation and clears your offline chat, draft and Undo history. Saved edits stay on disk."

    enum Work: Equatable { case dictation, chat, chatAndDictation }
    var heldWork: Work {
        if !isChatActive { return .dictation }
        return isDictationActive ? .chatAndDictation : .chat
    }

    /// Runs `body` after `delay` on the main actor; the returned closure cancels it.
    typealias Schedule = (TimeInterval, @escaping @MainActor () -> Void) -> () -> Void

    private var pendingRelaunch: (() -> Void)?
    private var cancelLimit: (() -> Void)?
    private let holdLimit: TimeInterval
    private let schedule: Schedule
    private(set) var isDictationActive = false
    weak var localChat: OnDeviceChat?
    private(set) var isChatActive = false
    private var observation: UUID?
    /// True once the limit passed and the person was asked again.
    private(set) var isAskingAgain = false

    /// Keeps what the person was writing, just before any update relaunch.
    var beforeRelaunch: () -> Void = {}
    /// True while a relaunch waits, so the app can say so; false when it ends.
    var onHoldChange: (Bool) -> Void = { _ in }
    /// The limit passed: ask the person whether to relaunch now or keep waiting.
    var onAskAgain: () -> Void = {}

    init(holdLimit: TimeInterval = UpdateRecordingGate.holdLimit, schedule: @escaping Schedule = UpdateRecordingGate.mainQueue) {
        self.holdLimit = holdLimit
        self.schedule = schedule
    }

    /// Whether an install is waiting for dictation or offline work.
    var isHoldingAnUpdate: Bool { pendingRelaunch != nil }

    /// Sparkle asks before it relaunches. True postpones; `relaunch` then runs when dictation
    /// lets go, or when the person says to.
    func shouldPostpone(relaunch: @escaping () -> Void) -> Bool {
        isChatActive = localChat?.holdsRelaunch == true
        guard isDictationActive || isChatActive else {
            beforeRelaunch()
            return false
        }
        pendingRelaunch = relaunch
        observeChat()
        isAskingAgain = false
        armLimit()
        onHoldChange(true)
        return true
    }

    /// The store says whether dictation holds the relaunch. It reports false only once the
    /// words are in the draft and any send they asked for has been made.
    func dictationActiveChanged(_ active: Bool) {
        let changed = isDictationActive != active
        isDictationActive = active
        resumeIfPossible(dictationChanged: changed)
    }

    // Observe only while Sparkle has a pending relaunch. Check after the
    // current event so clearing the editor to send a message cannot look idle.
    private func observeChat() {
        guard let localChat else { return }
        let token = UUID()
        observation = token
        withObservationTracking {
            _ = localChat.holdsRelaunch
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.observation == token else { return }
                self.resumeIfPossible()
                if self.isHoldingAnUpdate { self.observeChat() }
            }
        }
    }

    private func resumeIfPossible(dictationChanged: Bool = false) {
        guard isHoldingAnUpdate else { return }
        let wasChatActive = isChatActive
        isChatActive = localChat?.holdsRelaunch == true
        if !isDictationActive && !isChatActive {
            relaunchNow()
        } else if dictationChanged || wasChatActive != isChatActive {
            if isAskingAgain { onAskAgain() } else { onHoldChange(true) }
        }
    }

    /// The person chose to relaunch now, or dictation let go.
    func relaunchNow() {
        guard let relaunch = pendingRelaunch else { return }
        pendingRelaunch = nil
        observation = nil
        isChatActive = false
        isAskingAgain = false
        cancelLimit?()
        cancelLimit = nil
        onHoldChange(false)
        beforeRelaunch()
        relaunch()
    }

    /// The person chose to keep waiting: the relaunch still waits for dictation, and they are
    /// asked again after another `holdLimit`.
    func keepWaiting() {
        guard pendingRelaunch != nil else { return }
        isAskingAgain = false
        armLimit()
        onHoldChange(true)
    }

    private func armLimit() {
        cancelLimit?()
        cancelLimit = schedule(holdLimit) { [weak self] in self?.limitReached() }
    }

    private func limitReached() {
        cancelLimit = nil
        guard pendingRelaunch != nil else { return }
        isAskingAgain = true
        onAskAgain()
    }

    static let mainQueue: Schedule = { delay, body in
        let item = DispatchWorkItem { MainActor.assumeIsolated { body() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        return { item.cancel() }
    }
}

/// The reminder describes everything the person would lose by relaunching now.
@MainActor
enum UpdateHoldNotices {
    static let relaunchNowLabel = "Relaunch Now"
    static let keepWaitingLabel = "Keep Waiting"

    private static func message(for work: UpdateRecordingGate.Work, askingAgain: Bool) -> String {
        switch work {
        case .dictation: askingAgain ? UpdateRecordingGate.askAgainMessage : UpdateRecordingGate.heldMessage
        case .chat: UpdateRecordingGate.chatMessage
        case .chatAndDictation: UpdateRecordingGate.combinedMessage
        }
    }

    static func held(for work: UpdateRecordingGate.Work = .dictation, relaunchNow: @escaping @MainActor () -> Void) -> VaporNotice {
        VaporNotice(tone: .info, message: message(for: work, askingAgain: false),
                    primaryAction: VaporNoticeAction(label: relaunchNowLabel, perform: relaunchNow))
    }

    static func askAgain(for work: UpdateRecordingGate.Work = .dictation, relaunchNow: @escaping @MainActor () -> Void,
                         keepWaiting: @escaping @MainActor () -> Void) -> VaporNotice {
        VaporNotice(tone: .info, message: message(for: work, askingAgain: true),
                    primaryAction: VaporNoticeAction(label: relaunchNowLabel, perform: relaunchNow),
                    secondaryAction: VaporNoticeAction(label: keepWaitingLabel, perform: keepWaiting))
    }

    static func isUpdateHoldNotice(_ notice: VaporNotice?) -> Bool {
        notice?.message == UpdateRecordingGate.heldMessage || notice?.message == UpdateRecordingGate.askAgainMessage
            || notice?.message == UpdateRecordingGate.chatMessage || notice?.message == UpdateRecordingGate.combinedMessage
    }
}
