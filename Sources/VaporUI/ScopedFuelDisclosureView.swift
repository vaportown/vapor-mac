// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

@MainActor
struct ScopedFuelDisclosureView: View {
    let access: ScopedFuelDisclosure
    let display: ScopedFuelDisplay
    let source: ScopedFuelSource

    var body: some View {
        if let delivery = display.delivery {
            ScopedFuelReceiptView(access: access, display: display, delivery: delivery)
        } else if let point = display.selectedPoint {
            ScopedFuelReviewView(access: access, display: display, source: source, mark: point)
                .id([point.id, point.revision])
        }
    }
}

@MainActor
private struct ScopedFuelReviewView: View {
    let access: ScopedFuelDisclosure
    let display: ScopedFuelDisplay
    let source: ScopedFuelSource
    let mark: ScopedFuelSeries.Mark
    @State private var expanded = false
    @State private var availability: ScopedFuelDisclosure.Availability?
    @State private var project = ""
    @State private var recipient = ""
    @State private var request: ScopedFuelDisclosure.Request?
    @State private var preview: ScopedFuelDisclosure.Preview?
    @State private var pending = false
    @State private var expired = false
    @State private var unavailable = false
    @State private var work: Task<Void, Never>?
    @State private var epoch = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !expanded {
                Button("Review for a model session…") { checkAvailability() }
                    .accessibilityIdentifier("scoped-fuel-model-open")
            } else if availability != .available {
                if let availability {
                    if availability == .update {
                        Text("To send a Fuel point to a session, update the Vapor host and CLI on this Mac.").font(VaporFont.reading(13))
                            .accessibilityIdentifier("scoped-fuel-model-update")
                    } else {
                        Text("Model disclosure is unavailable for this point.").font(VaporFont.reading(13))
                    }
                    Button("Retry") { checkAvailability() }
                        .accessibilityIdentifier("scoped-fuel-model-unavailable")
                } else {
                    Text("Checking this Mac…")
                }
                Button("Cancel") { close() }
                    .accessibilityIdentifier("scoped-fuel-model-check-cancel")
            } else if let request, let preview {
                Text("Review model disclosure").font(VaporFont.bold(14))
                Text(preview.line).textSelection(.enabled)
                Text(request.host + " · " + request.project)
                Text("Session " + preview.destination.task_id)
                Text("Provider " + preview.destination.provider + " · Model " + (preview.destination.model ?? "unspecified"))
                Text("Payer " + preview.destination.payer)
                Button("Send this line to the selected session") { send(request, preview: preview) }
                    .disabled(pending).accessibilityIdentifier("scoped-fuel-model-confirm")
                    .task(id: preview.request_id) {
                        let remaining = Double(preview.expires_at) - Date().timeIntervalSince1970
                        if remaining > 0 {
                            // The host's reviewed receipt is short-lived. Recheck on wake as
                            // wall clocks may move while the app is suspended.
                            do { try await Task.sleep(for: .seconds(min(remaining, 600))) } catch { return }
                        }
                        if !Task.isCancelled, self.preview?.request_id == preview.request_id,
                           Double(preview.expires_at) <= Date().timeIntervalSince1970 { expire() }
                    }
                Button("Cancel disclosure") { display.submit(.cancel, request: request, through: access) }
                    .disabled(pending)
            } else {
                TextField("Project for this point", text: $project)
                    .accessibilityIdentifier("scoped-fuel-model-project")
                TextField("Session ID", text: $recipient).font(VaporFont.code(14))
                    .accessibilityIdentifier("scoped-fuel-model-recipient")
                Button("Preview exact line and recipient") { prepare() }
                    .disabled(pending || requestForInput == nil).accessibilityIdentifier("scoped-fuel-model-prepare")
                if expired { Text("This review expired. Request a new preview to continue.").font(VaporFont.reading(13)).accessibilityIdentifier("scoped-fuel-model-expired") }
                if unavailable { Text("Model disclosure unavailable for this point and session.").font(VaporFont.reading(13)) }
                Button("Cancel") { close() }
            }
        }
        .onChange(of: mark) { _, _ in close() }
        .onDisappear { close() }
    }
    private func checkAvailability() {
        retire()
        expanded = true
        availability = nil
        let key = epoch
        work = Task {
            let result = await access.availability(source.host)
            guard !Task.isCancelled, key == epoch else { return }
            availability = result
        }
    }
    private func close() {
        retire()
        expanded = false
        availability = nil
    }
    private var requestForInput: ScopedFuelDisclosure.Request? {
        ScopedFuelDisclosure.Request(source: source, mark: mark, project: project, session: recipient)
    }
    private func retire() {
        epoch = UUID()
        work?.cancel()
        request = nil
        preview = nil
        pending = false
        unavailable = false
        expired = false
    }
    private func prepare() {
        guard expanded, availability == .available, !pending, let subject = requestForInput else { return }
        let key = epoch
        pending = true
        expired = false
        unavailable = false
        work = Task {
            do {
                let proposal = try await access.prepare(subject)
                guard !Task.isCancelled, key == epoch else { return }
                // The person can edit the form while the host is resolving the recipient.
                guard subject.project.utf8.elementsEqual(project.utf8), subject.recipient.utf8.elementsEqual(recipient.utf8) else { pending = false; return }
                request = subject
                preview = proposal
            } catch { if key == epoch { unavailable = true } }
            if key == epoch { pending = false }
        }
    }
    private func send(_ subject: ScopedFuelDisclosure.Request, preview: ScopedFuelDisclosure.Preview) {
        guard !pending, request?.id == subject.id, self.preview?.request_id == preview.request_id else { return }
        guard Double(preview.expires_at) > Date().timeIntervalSince1970 else { expire(); return }
        display.submit(.send(preview), request: subject, through: access)
    }
    private func expire() {
        retire()
        expired = true
    }
}

@MainActor
private struct ScopedFuelReceiptView: View {
    let access: ScopedFuelDisclosure
    let display: ScopedFuelDisplay
    let delivery: ScopedFuelDisplay.Delivery

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(statusText).font(VaporFont.reading(13))
            Text("Receipt " + delivery.receipt.id).font(VaporFont.regular(11)).textSelection(.enabled)
            if let outcome = delivery.outcome {
                if outcome != .expired {
                    Button("Check delivery status") { display.check(delivery.receipt, through: access) }
                        .accessibilityIdentifier("scoped-fuel-model-status")
                }
                Button("Close receipt") { display.dismiss(delivery.receipt) }
            }
        }
    }

    private var statusText: String {
        switch delivery.outcome {
        case nil: "Checking the host…"
        case .expired: "This review expired. Request a new preview to continue."
        case .unconfirmed, .received(.outcome_unknown): "Delivery outcome unconfirmed."
        case .received(.prepared): "Prepared on the host."
        case .received(.queued): "Queued for the enrolled session."
        case .received(.delivered): "Delivered to the enrolled session."
        case .received(.refused): "The host declined this disclosure."
        }
    }
}
