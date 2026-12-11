// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation
import SwiftUI
import VaporMacCore

@MainActor @Observable
final class PairedNotificationDisplay {
    enum Phase: Equatable { case checking, ready, sending, receipt(PairedNotificationDisposition), unavailable }
    private(set) var phase: Phase = .checking
    private(set) var shown: PairedNotificationAccess.Shown?
    var form: NotificationFormRecord? { shown?.form }
    private(set) var receiptID: String?
    private(set) var differentAnswer = false
    private var epoch = UUID()
    private var scope: String?
    private var originalFingerprint: String?
    private var formWithdrawn = false

    func clear() {
        epoch = UUID()
        scope = nil
        originalFingerprint = nil
        formWithdrawn = false
        shown = nil
        receiptID = nil
        differentAnswer = false
        phase = .checking
    }

    private func present(_ latest: PairedNotificationAccess.Shown) {
        guard !formWithdrawn, originalFingerprint == nil || originalFingerprint == latest.fingerprint else {
            formWithdrawn = true
            shown = nil
            phase = .unavailable
            return
        }
        originalFingerprint = latest.fingerprint
        shown = latest
        phase = .ready
    }

    private func retirePrincipal() {
        clear()
        phase = .unavailable
    }

    /// Opening or refreshing consults the current record or prior receipt. It performs no write.
    func open(_ access: PairedNotificationAccess) async {
        if scope != access.subject.mountID { clear(); scope = access.subject.mountID }
        guard phase != .sending else { return }
        let current = UUID()
        epoch = current
        shown = nil
        phase = .checking
        var recovering = false
        do {
            if let saved = try access.remembered() {
                recovering = true
                let disposition = try await access.status(saved)
                guard current == epoch, !Task.isCancelled else { return }
                receiptID = disposition == .unavailable ? nil : saved
                phase = .receipt(disposition)
            } else {
                receiptID = nil
                let latest = try await access.show()
                guard current == epoch, !Task.isCancelled else { return }
                present(latest)
            }
        } catch PairedNotificationError.principalChanged {
            if current == epoch { retirePrincipal() }
        } catch {
            guard current == epoch, !Task.isCancelled else { return }
            shown = nil
            phase = recovering || receiptID != nil ? .receipt(.outcomeUnknown) : .unavailable
        }
    }

    func revalidate(_ access: PairedNotificationAccess) async {
        guard phase == .ready, scope == access.subject.mountID else { return }
        let current = epoch
        do {
            let fresh = try await access.show()
            guard current == epoch, !Task.isCancelled, phase == .ready else { return }
            present(fresh)
        } catch PairedNotificationError.principalChanged {
            if current == epoch { retirePrincipal() }
        } catch {
            guard current == epoch, !Task.isCancelled, phase == .ready else { return }
            shown = nil
            phase = .unavailable
        }
    }

    func reviewAgain(_ access: PairedNotificationAccess) async {
        guard scope == access.subject.mountID, case .receipt(.notApplied) = phase, receiptID != nil else { return }
        let current = UUID()
        epoch = current
        phase = .checking
        do {
            let fresh = try await access.show()
            guard current == epoch, !Task.isCancelled else { return }
            differentAnswer = false
            present(fresh)
        } catch PairedNotificationError.principalChanged {
            if current == epoch { retirePrincipal() }
        } catch {
            guard current == epoch, !Task.isCancelled else { return }
            shown = nil
            phase = .unavailable
        }
    }

    func submit(_ input: NotificationFormSubmission, access: PairedNotificationAccess) async {
        guard scope == access.subject.mountID, phase == .ready, let reviewed = form, access.admits(input, reviewed: reviewed) else { return }
        if let receiptID, receiptID != input.request_id { differentAnswer = true; return }
        let current = UUID()
        epoch = current
        do {
            // A locked or full store blocks the attempt. Recovery needs only this opaque ID.
            try access.remember(input.request_id)
        } catch PairedNotificationError.principalChanged {
            retirePrincipal()
            return
        } catch {
            phase = .unavailable
            shown = nil
            return
        }
        receiptID = input.request_id
        shown = nil
        differentAnswer = false
        phase = .sending
        do {
            let reply = try await access.send(input, reviewed: reviewed)
            guard current == epoch, !Task.isCancelled else { return }
            if reply == .unavailable { receiptID = nil }
            phase = .receipt(reply)
        } catch PairedNotificationError.principalChanged {
            if current == epoch { retirePrincipal() }
        } catch {
            guard current == epoch, !Task.isCancelled else { return }
            phase = .receipt(.outcomeUnknown)
        }
    }
}

/// One person-approved request for the signed-in phone. Only the current device's
/// opaque receipt disposition survives submission; other actors' answers stay private.
@MainActor
public struct PairedNotificationFormView: View {
    let access: PairedNotificationAccess
    public init(access: PairedNotificationAccess) { self.access = access }
    public var body: some View {
        PairedNotificationContent(access: access).id(access.subject.mountID)
    }
}

@MainActor
private struct PairedNotificationContent: View {
    let access: PairedNotificationAccess
    @Environment(\.scenePhase) private var scene
    @State private var display = PairedNotificationDisplay()
    @State private var refresh = UUID()
    @State private var work: Task<Void, Never>?
    @State private var scroll = VaporScrollController()

    var body: some View {
        VaporSmoothScrollView(controller: scroll) {
            VStack(alignment: .leading, spacing: 10) {
                if let form = display.form, display.phase == .ready {
                    Text(form.title).font(VaporFont.bold(18)).accessibilityAddTraits(.isHeader)
                    if let body = form.body { Text(body) }
                    if let detail = form.detail { Text(detail).foregroundStyle(VaporTheme.secondaryInk) }
                    if display.differentAnswer { Text("Re-enter the original answer to retry this receipt.") }
                    NotificationAnswerControls(subject: access.subject, deviceID: access.locator.device_id, record: form) { input in
                        work = Task { await display.submit(input, access: access) }
                    }.id(display.shown?.fingerprint)
                } else {
                    Text(status).accessibilityIdentifier("paired-notification-status")
                    if let id = display.receiptID { Text("Receipt " + id).font(VaporFont.regular(11)) }
                    if display.phase == .receipt(.notApplied) {
                        Button("Review the request again") { work = Task { await display.reviewAgain(access) } }
                    }
                }
                if display.phase != .sending { Button("Check current status") { refresh = UUID() } }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
        }
        .background(VaporTheme.panelBg).foregroundStyle(VaporTheme.ink)
        .task(id: refresh) {
            guard scene == .active else { return }
            await display.open(access)
        }
        .task(id: display.phase == .ready) {
            guard scene == .active, display.phase == .ready else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                await display.revalidate(access)
            }
        }
        .onChange(of: scene) { _, new in
            work?.cancel()
            display.clear()
            refresh = UUID()
        }
        .onDisappear { work?.cancel(); display.clear() }
    }

    private var status: String {
        switch display.phase {
        case .checking: "Checking this request…"
        case .ready: ""
        case .sending: "Submitting answer…"
        case .unavailable, .receipt(.unavailable): "Request unavailable."
        case .receipt(.applied): "Your answer was accepted."
        case .receipt(.alreadyResolvedElsewhere): "This request was resolved elsewhere."
        case .receipt(.notApplied): "Your answer has not been applied."
        case .receipt(.outcomeUnknown): "Answer unconfirmed. Check the receipt for its current status."
        }
    }
}
