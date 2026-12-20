// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import UniformTypeIdentifiers
import VaporMacCore
import VaporUI

/// General Settings only. The welcome screen keeps the two copy commands.
struct OpenCodeProjectSetup: View {
    private typealias Status = OpenCodeTerminal.Status
    typealias Launch = @MainActor (OpenCodeSource, NearbyFolder.Root, @MainActor () -> Bool) async -> OpenCodeTerminal.Status

    let store: PoolStore
    var choose: (() -> URL)? = nil
    var inspect: (URL) async throws -> NearbyFolder.Root = OpenCodeTerminal.inspect
    var launch: Launch = { source, project, current in
        await OpenCodeTerminal.open(source, in: project, current: current)
    }

    private struct Job {
        enum Step { case select(URL), start(OpenCodeSource, NearbyFolder.Root) }
        let step: Step
        let visit: UInt64
        let id = UUID()
    }

    @State private var expanded = false
    @State private var picking = false
    @State private var pickerVisit: UInt64?
    @State private var job: Job?
    @State private var project: NearbyFolder.Root?
    @State private var projectVisit: UInt64?
    @State private var status: Status?
    @State private var service: OpenCodeSource?

    var body: some View {
        // AppKit may retain the view after closing Settings. The visit ends
        // both on close and when the connection changes, even on a fast return.
        let visit = store.windowToolVisit
        if store.usesManagedHostEndpoint, !store.openCodeHandoff.needsCheck {
            VaporDisclosure("Open a project in Terminal", expanded: $expanded, identifier: "vapor.opencode.project") {
                VStack(alignment: .leading, spacing: 7) {
                    if let project {
                        Text(verbatim: project.url.path)
                            .font(VaporFont.code(12)).foregroundStyle(VaporTheme.ink)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("vapor.opencode.folder")
                    }
                    if let status, let message = message(status) {
                        Text(message)
                            .textSelection(.enabled)
                            .foregroundStyle(status == .requested ? VaporTheme.ink : VaporTheme.warn)
                            .accessibilityIdentifier("vapor.opencode.result")
                    }
                    if job != nil {
                        Text(service == nil ? "Checking the folder…" : "Requesting Terminal…")
                    } else if status == .requested {
                        Button("Done") { expanded = false }
                            .accessibilityIdentifier("vapor.opencode.done")
                    } else if let project {
                        Text("Ollama runs locally. OpenRouter sends requests to a paid service outside your subscriptions. Review setup and tools in Terminal. Your draft stays here.")
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 6) { options(project) }.fixedSize()
                            VStack(alignment: .leading, spacing: 6) { options(project) }
                        }
                        Button("Change folder") { clear() }
                            .accessibilityIdentifier("vapor.opencode.change")
                    } else if status == .manual || status == .outsideSession {
                        Button("Back") { clear() }
                            .accessibilityIdentifier("vapor.opencode.back")
                    } else {
                        Text("Choose a folder on this Mac. You’ll review it before opening a separate terminal.")
                        Button("Choose project folder…") {
                            guard job == nil, !picking, store.usesManagedHostEndpoint,
                                  visit == store.windowToolVisit, store.openCodeHandoff.state == .ready else { return }
                            if let choose { submit(.select(choose())) }
                            else {
                                pickerVisit = visit
                                picking = true
                            }
                        }
                        .accessibilityIdentifier("vapor.opencode.choose")
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .font(VaporFont.reading(12))
                .foregroundStyle(VaporTheme.inkMuted)
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                .disabled(store.openCodeHandoff.state != .ready)
            }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
                guard pickerVisit == visit, visit == store.windowToolVisit else { return }
                pickerVisit = nil
                if case .success(let url) = result { submit(.select(url)) }
            }
            .task(id: job?.id) { [job] in if let job { await perform(job) } }
            .onChange(of: expanded) { _, open in if !open { clear() } }
            .onChange(of: visit) { _, _ in clear() }
            .onDisappear { clear(); expanded = false }
        }
    }

    @ViewBuilder private func options(_ project: NearbyFolder.Root) -> some View {
        Button("Set up Ollama") { submit(.start(.local, project)) }
            .accessibilityIdentifier("vapor.opencode.open.local")
        Button("Set up OpenRouter · paid") { submit(.start(.paid, project)) }
            .accessibilityIdentifier("vapor.opencode.open.paid")
    }

    private func submit(_ step: Job.Step) {
        guard expanded, job == nil, store.usesManagedHostEndpoint, store.openCodeHandoff.state == .ready else { return }
        // An old accessibility action may outlive the button that offered
        // it. In particular, don't repeat an unconfirmed terminal request.
        switch step {
        case .select:
            guard project == nil, status == nil || status == .changed else { return }
            service = nil
        case .start(let source, let root):
            guard project === root, projectVisit == store.windowToolVisit,
                  status == nil || status == .busy || status == .reviewRequired || status == .blocked
            else { return }
            service = source
        }
        status = nil
        job = Job(step: step, visit: store.windowToolVisit)
    }

    private func perform(_ request: Job) async {
        func current() -> Bool {
            !Task.isCancelled && expanded && job?.id == request.id && store.usesManagedHostEndpoint
                && store.windowToolVisit == request.visit
        }
        guard current() else { return }
        switch request.step {
        case .select(let url):
            let result = try? await inspect(url)
            guard current() else { return }
            project = result
            projectVisit = request.visit
            if result == nil { status = .changed }
        case .start(let source, let root):
            let result = await store.openCodeHandoff.request(current: current) {
                await launch(source, root, current)
            }
            guard let result, current() else {
                if job?.id == request.id { clear() }
                return
            }
            status = result
            switch result {
            case .busy, .reviewRequired, .blocked: break
            default: project = nil
            }
        }
        job = nil
    }

    private func clear() {
        job = nil
        project = nil
        projectVisit = nil
        service = nil
        status = nil
        picking = false
        pickerVisit = nil
    }

    private func message(_ status: Status) -> String? {
        switch status {
        case .manual: "This CLI couldn’t confirm support for opening Terminal. Use a copy command above or update the Vapor CLI."
        case .changed: "Choose an accessible project folder on this Mac again."
        case .outsideSession: "Reopen Vapor from Applications outside an agent session to set up OpenCode."
        case .requested: service == .local
            ? "Terminal reached the folder. Continue there to choose an Ollama model and review the project."
            : "Terminal reached the folder. Review OpenRouter sign-in, spending and access there before starting."
        case .unconfirmed: nil // Shown in both Welcome and General by OpenCodeSetup.
        case .busy: "OpenRouter is busy. Wait for sign-in, checkout or the current request to finish, or choose Ollama."
        case .reviewRequired: "Run vapor opencode usage. If still paused, check OpenRouter activity before running vapor opencode resolve. Confirming a missing receipt counts the full reservation against your weekly limit."
        case .blocked: "Vapor couldn’t open Terminal. Check the folder or use a copy command above."
        }
    }
}
