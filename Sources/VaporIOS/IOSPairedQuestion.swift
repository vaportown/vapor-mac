// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Combine
import SwiftUI
import UIKit
import VaporMacCore
import VaporUI
import VisionKit

/// Scanning a question is separate from granting access to summaries or a browser.
/// No fields are mounted until the host verifies the scanned grant for this phone.
struct IOSPairedQuestion: View {
    let store: IOSPoolStore
    let task: TaskRecord
    let visit: UUID
    @Environment(\.scenePhase) private var scene
    @State private var scanning = false
    @State private var question: PairedSessionQuestion?
    @State private var previous: PairedReceipt?
    @State private var outcome: PairedReceipt.Outcome?
    @State private var checking = false
    @State private var error: String?
    @State private var operation: Task<Void, Never>?
    #if DEBUG && targetEnvironment(simulator)
    @State private var withdrawn = false
    #endif

    /// A reused wrapper must dismiss the prior editor, including any unsubmitted reply.
    struct Identity: Hashable {
        let visit: UUID
        let session: PairedQuestionSession

        init(_ row: TaskRecord, visit: UUID) {
            self.visit = visit
            session = PairedQuestionSession(row)
        }
    }

    private static func live(_ store: IOSPoolStore, task: TaskRecord, visit: UUID) -> Bool {
        guard store.accountVisit == visit, store.isSignedIn, store.selectedTab == .tasks,
              !store.updateRequired, !store.state.subscriptionRequired, store.sessionActivity.isCurrent(task),
              store.macChoices.permitsMissionSession(task.hostId),
              let row = store.sessionSelection.inspected(in: store.state.filteredTasks),
              row.state.isActive, Identity(row, visit: visit) == Identity(task, visit: visit) else { return false }
        return true
    }

    private var current: Bool { Self.live(store, task: task, visit: visit) }
    private var canRecover: Bool { scene == .active && question == nil && !scanning && current }

    private var fixture: Bool {
        #if DEBUG && targetEnvironment(simulator)
        return store.isPreview && IOSPreview.isQuestionFixture
        #else
        return false
        #endif
    }

    private let unavailable = "Request unavailable. Check that your Mac is online and still sharing this request with this iPhone."

    var body: some View {
        if (!store.isPreview || fixture) && current {
            VStack(alignment: .leading, spacing: 8) {
                if let question, scene == .active {
                    content(question)
                } else if scanning {
                    Text("On your Mac, share the question or permission request with this iPhone. Tap its code in the viewfinder.")
                    IOSTabScanner(scanned: scanned, unavailable: cameraFailed)
                        .frame(height: 240)
                        .clipShape(RoundedRectangle(cornerRadius: IOSMetric.groupRadius))
                        .accessibilityLabel("Scan the question code on your Mac")
                } else {
                    if scene == .active { recovery }
                    if let error { Text(error).foregroundStyle(VaporTheme.inkMuted) }
                    Button("Scan request") { begin() }
                        .disabled(checking)
                        .accessibilityHint("Scan a question or a one-time permission request shared from your Mac.")
                        .accessibilityIdentifier("ios.question.scan")
                }
                if scanning || question != nil {
                    Button(scanning ? "Cancel" : "Close request") { close() }
                        .buttonStyle(.ios(.ghost, fill: true))
                        .accessibilityIdentifier("ios.question.close")
                }
            }
            .font(IOSType.reading)
            .foregroundStyle(VaporTheme.ink)
            .buttonStyle(.ios(.secondary, fill: true))
            .privacySensitive()
            .task(id: canRecover) {
                guard canRecover, !Task.isCancelled else { return }
                previous = outstandingReceipt()
            }
            .task(id: previous.map(ObjectIdentifier.init)) { [receipt = previous] in
                guard let receipt, !Task.isCancelled, previous === receipt else { return }
                do { try await Task.sleep(for: .seconds(Int64(receipt.secondsRemaining))) } catch { return }
                guard !Task.isCancelled, canRecover, previous === receipt else { return }
                receipt.expire()
                previous = nil
                operation?.cancel()
                checking = false
                outcome = .unavailable
            }
            // SwiftUI can start a cancelled observer after the scan replaced
            // its @State. Only the instance that scheduled this task may run.
            .task(id: question.map(ObjectIdentifier.init)) { [question] in
                guard let question, !Task.isCancelled, self.question === question else { return }
                await question.check()
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    guard !Task.isCancelled, scene == .active, self.question === question else { return }
                    if question.phase == .ready { await question.check() }
                    if [.applied, .elsewhere, .expired, .unavailable].contains(question.phase) { return }
                }
            }
            .onChange(of: scene) { _, phase in
                if phase == .background || (!scanning && phase != .active) { close() }
            }
            .onDisappear { close() }
        }
    }

    @ViewBuilder private var recovery: some View {
        if checking {
            Text("Checking the last answer with your Mac…")
        } else if let previous {
            Text(outcome == .unknown
                 ? "Still unconfirmed. Check again when your Mac is online."
                 : "Your last answer is unconfirmed. Checking its receipt won’t resend it.")
                .accessibilityIdentifier("ios.question.pending")
            Button("Check last answer") {
                guard canRecover, !checking, self.previous === previous else { return }
                checking = true
                operation = Task {
                    let result = await previous.check()
                    guard !Task.isCancelled, canRecover, self.previous === previous else { return }
                    checking = false
                    if result != .unknown { self.previous = nil }
                    outcome = result
                }
            }
            .accessibilityIdentifier("ios.question.resume")
        } else if let outcome {
            let message = switch outcome {
            case .applied: "Your Mac received your last answer."
            case .elsewhere: "This request was answered elsewhere."
            case .notApplied: "Your Mac hasn’t recorded the answer. Scan the original code to review it again."
            case .unknown, .unavailable: "This receipt is unavailable. Check your Mac before answering again."
            }
            Text(message).accessibilityIdentifier("ios.question.result")
        }
    }

    private func outstandingReceipt() -> PairedReceipt? {
        let live: @MainActor () -> Bool = { [weak store, task, visit] in
            guard let store else { return false }
            return Self.live(store, task: task, visit: visit)
        }
        #if DEBUG && targetEnvironment(simulator)
        if fixture { return try? PairedReceipt.synthetic(task: task, id: IOSPreview.questionTestID, current: live) }
        #endif
        guard !store.isPreview, let token = store.cloudToken else { return nil }
        return try? PairedReceipt.open(task: task, deviceCredential: token, current: live)
    }

    @ViewBuilder
    private func content(_ item: PairedSessionQuestion) -> some View {
        switch item.phase {
        case .checking: Text("Checking this request with your Mac…")
        case .ready:
            if let form = item.form {
                let permission = form.request?.answer?.kind == "approval"
                if permission {
                    decision(form)
                } else {
                    VaporMarkdown(form.title, size: 17, isTitle: true).accessibilityAddTraits(.isHeader)
                    if let body = form.body, !body.isEmpty { VaporMarkdown(body) }
                    if let detail = form.detail, !detail.isEmpty { VaporMarkdown(detail) }
                }
                if item.sameAnswerRequired { Text(permission ? "Review the same decision to retry." : "Re-enter the same answer to retry.") }
                NotificationAnswerControls(subject: item.subject, record: form, current: current) { answer in
                    guard current, scene == .active, item === question else { return }
                    operation = Task { await item.submit(answer) }
                }
                .id(ObjectIdentifier(item))
                .task(id: item.expiryID) { await item.waitForExpiry() }
                .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)
                    .merge(with: NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification))
                    .receive(on: RunLoop.main)) { _ in
                    guard scene == .active, item === question else { return }
                    item.clockDidChange()
                }
                #if DEBUG && targetEnvironment(simulator)
                if fixture && permission {
                    if form.request?.expires != nil {
                        Button("Advance to deadline") { item.advanceToSyntheticDeadline() }
                            .accessibilityIdentifier("ios.question.expire")
                    } else {
                        Button("Withdraw on Mac") {
                            withdrawn = true
                            operation = Task { await item.check() }
                        }
                        .accessibilityIdentifier("ios.question.withdraw")
                    }
                }
                #endif
            }
        case .sending: Text("Sending answer…")
        case .applied: Text("Your Mac received this answer.").accessibilityIdentifier("ios.question.received")
        case .elsewhere: Text("This question was already answered elsewhere.")
        case .unconfirmed:
            Text("Delivery is unconfirmed. Checking the receipt won’t resend your answer.")
            Button("Check receipt") { operation = Task { await item.check() } }
                .accessibilityIdentifier("ios.question.receipt")
        case .notApplied:
            Text("Your Mac hasn’t recorded this answer. You can review and retry the same answer.")
            Button("Review again") { operation = Task { await item.check() } }
        case .expired:
            Text("Time to answer has passed. Close this request to scan a new one.")
                .accessibilityIdentifier("ios.question.expired")
        case .unavailable: Text(unavailable).accessibilityIdentifier("ios.question.unavailable")
        }
    }

    /// Keep every character of the request visible. Its contents cannot
    /// create tappable links or masquerade as an action outside the card.
    private func decision(_ form: NotificationFormRecord) -> some View {
        let name = store.state.hostName(for: task.hostId) ?? task.hostId ?? "your Mac"
        return VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: "One-time permission on " + name)
                .font(IOSType.headline)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("ios.permission.recipient")
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: form.title).font(IOSType.headline)
                    .accessibilityIdentifier("ios.permission.title")
                if let body = form.body, !body.isEmpty {
                    Text(verbatim: body).accessibilityIdentifier("ios.permission.body")
                }
                if let detail = form.detail, !detail.isEmpty {
                    Text(verbatim: detail).font(IOSType.reading.monospaced())
                        .accessibilityIdentifier("ios.permission.detail")
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(VaporTheme.panelBg, in: RoundedRectangle(cornerRadius: IOSMetric.groupRadius))
            Text("Your decision applies only to this request. Review it before sending.")
                .font(IOSType.caption).foregroundStyle(VaporTheme.inkMuted)
                .accessibilityIdentifier("ios.permission.scope")
        }
    }

    private func begin() {
        guard current, scene == .active else { return }
        close()
        #if DEBUG && targetEnvironment(simulator)
        if fixture {
            let timed = withdrawn
            withdrawn = false
            let state = $withdrawn
            question = try? PairedSessionQuestion.synthetic(task: task, id: IOSPreview.questionTestID,
                permission: IOSPreview.isPermissionFixture, timed: timed, withdrawn: { state.wrappedValue })
            return
        }
        #endif
        guard !store.isPreview else { return }
        scanning = true
        if !DataScannerViewController.isSupported { cameraFailed() }
    }

    private func scanned(_ code: String) {
        guard scanning, !store.isPreview, current, scene == .active, let token = store.cloudToken else { return }
        scanning = false
        do {
            question = try PairedSessionQuestion.open(code: code, task: task, deviceCredential: token) {
                [weak store, task, visit] in
                guard let store else { return false }
                return Self.live(store, task: task, visit: visit)
            }
        } catch { self.error = unavailable }
    }

    private func cameraFailed() {
        guard scanning else { return }
        close()
        error = "Scanning requires a supported camera. Check camera access in Settings and try again."
    }

    private func close() {
        question?.stop()
        operation?.cancel()
        operation = nil
        scanning = false
        question = nil
        previous = nil
        outcome = nil
        checking = false
        error = nil
    }
}
