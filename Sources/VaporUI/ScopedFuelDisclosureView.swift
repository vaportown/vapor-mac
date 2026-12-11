// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

@MainActor
struct ScopedFuelDisclosureView: View {
    let access: ScopedFuelDisclosure
    let source: ScopedFuelSource
    let mark: ScopedFuelSeries.Mark
    @State private var expanded = false
    @State private var project = ""
    @State private var recipient = ""
    @State private var request: ScopedFuelDisclosure.Request?
    @State private var preview: ScopedFuelDisclosure.Preview?
    @State private var phase: ScopedFuelDisclosure.Phase?
    @State private var pending = false
    @State private var expired = false
    @State private var unavailable = false
    @State private var work: Task<Void, Never>?
    @State private var epoch = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !expanded {
                Button("Review for an existing model session…") { expanded = true }
                    .accessibilityIdentifier("scoped-fuel-model-open")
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
                Button("Cancel disclosure") { cancel(request) }.disabled(pending)
            } else if let request {
                if pending { Text("Checking the host…") }
                else {
                    Text(statusText)
                    Text("Receipt " + request.id).font(VaporFont.regular(11)).textSelection(.enabled)
                    Button("Check delivery status") { check(request) }
                        .accessibilityIdentifier("scoped-fuel-model-status")
                    Button("Close receipt") { retire(); expanded = false }
                }
            } else {
                TextField("Project for this point", text: $project)
                    .accessibilityIdentifier("scoped-fuel-model-project")
                TextField("Existing session ID", text: $recipient)
                    .accessibilityIdentifier("scoped-fuel-model-recipient")
                Button("Preview exact line and recipient") { prepare() }
                    .disabled(pending || requestForInput == nil).accessibilityIdentifier("scoped-fuel-model-prepare")
                if expired { Text("This review expired. Request a new preview to continue.").accessibilityIdentifier("scoped-fuel-model-expired") }
                if unavailable { Text("Model disclosure unavailable for this point and session.") }
                Button("Cancel") { retire(); expanded = false }
            }
        }.onDisappear { retire() }
    }
    private var requestForInput: ScopedFuelDisclosure.Request? {
        ScopedFuelDisclosure.Request(source: source, mark: mark, project: project, session: recipient)
    }
    private var statusText: String {
        switch phase {
        case .prepared: "Prepared on the host."
        case .queued: "Queued for the enrolled session."
        case .outcome_unknown, nil: "Delivery outcome unconfirmed."
        case .delivered: "Delivered to the enrolled session."
        case .refused: "The host declined this disclosure."
        }
    }
    private func retire() {
        epoch = UUID()
        work?.cancel()
        request = nil
        preview = nil
        phase = nil
        pending = false
        unavailable = false
        expired = false
    }
    private func prepare() {
        guard !pending, let subject = requestForInput else { return }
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
                request = subject; preview = proposal; phase = .prepared
            } catch { if key == epoch { unavailable = true } }
            if key == epoch { pending = false }
        }
    }
    private func send(_ subject: ScopedFuelDisclosure.Request, preview: ScopedFuelDisclosure.Preview) {
        guard !pending, request?.id == subject.id else { return }
        guard Double(preview.expires_at) > Date().timeIntervalSince1970 else { expire(); return }
        self.preview = nil
        pending = true
        let key = epoch
        work = Task {
            let result = await access.confirm(subject, preview: preview)
            guard !Task.isCancelled, epoch == key else { return }
            pending = false
            switch result {
            case .received(let verified): phase = verified
            case .unconfirmed: phase = nil
            case .expired: expire()
            }
        }
    }
    private func expire() {
        retire()
        expired = true
    }
    private func cancel(_ subject: ScopedFuelDisclosure.Request) {
        guard !pending else { return }
        preview = nil
        perform { try await access.cancel(subject) }
    }
    private func check(_ subject: ScopedFuelDisclosure.Request) {
        guard !pending else { return }
        perform { try await access.status(subject) }
    }
    private func perform(_ run: @escaping @MainActor () async throws -> ScopedFuelDisclosure.Phase) {
        pending = true
        let key = epoch
        work = Task {
            let result = try? await run()
            guard !Task.isCancelled, key == epoch else { return }
            phase = result
            pending = false
        }
    }
}
