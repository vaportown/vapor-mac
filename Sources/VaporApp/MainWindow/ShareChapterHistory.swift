// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI
import VaporMacCore
import VaporTabLink
import VaporUI

/// Both invitations are local to the visible session. Each grants different
/// access and has its own code, transport and lifetime.
@MainActor struct NearbyChapterSelection {
    let store: PoolStore
    let model: MainWindowModel
    let scope: SharedChapterScope
    let request: SessionChapterRequest
    let current: @MainActor () -> Bool

    func selected(_ generation: UInt64) throws -> TaskRecord {
        guard !Task.isCancelled, NSApp.isActive, current(), store.canReadLocalChapters, store.isMainWindowOpen,
              store.isSignedInToCloud, store.connectionGeneration == generation, store.sessionsCurrent,
              !store.selectionNeedsSessionList, !store.state.subscriptionRequired,
              SessionIdentity.same(request.hostID, store.confirmedApprovalHost),
              let row = scope.resolve(in: store.state),
              SessionChapterRequest(task: row, features: store.daemonFeatures, local: true) == request
        else { throw CocoaError(.fileReadNoPermission) }
        return row
    }

    func replaceAccess(withdraw: @escaping () -> Void) -> SharedChapterAccess {
        store.chapterAccess?.revoke()
        let grant = SharedChapterAccess(scope: scope, withdraw: withdraw)
        store.chapterAccess = grant
        model.chapterAccess = grant
        return grant
    }
}

/// Only a confirmed response for this visit can distinguish an activity-only
/// session from a failed read. Keep the chapter and its private text local.
enum ChapterShareCheck: Equatable {
    case noSummary
    case ready(binding: Data, trail: String)

    @MainActor static func run(validate: @MainActor () throws -> TaskRecord,
                               binding: @MainActor () async throws -> Data,
                               read: @MainActor () async throws -> SessionChapters?) async throws -> Self {
        try Task.checkCancellation()
        _ = try validate()
        let owner = try await binding()
        try Task.checkCancellation()
        _ = try validate()
        let page = try await read()
        try Task.checkCancellation()
        let row = try validate()
        guard let page else { throw CocoaError(.fileReadNoPermission) }
        guard page.source == .summaries, let latest = page.latestTurn else { return .noSummary }
        // A first turn can have only a local status or excerpt. Reuse the
        // phone projection. Later pages may still have readable earlier turns.
        if latest.turn == 1 {
            let shared = try SharedChapterHistory(page, prompt: row.prompt)
            guard shared.latest != nil || shared.chapters.last?.summary != nil else { return .noSummary }
        }
        return .ready(binding: owner, trail: page.trailSessionID)
    }
}

struct ChapterShareOffer: View {
    enum Failure: String {
        case noSummary = "There was no chapter summary to share. Try again when a summary appears on this Mac."
        case ended = "Sharing ended. Check both devices use the same vapor.town account and local network, then create a new code."
    }

    let failure: Failure?
    let reviewing: Bool
    let review: @MainActor () -> Void
    let allow: @MainActor () -> Void

    var body: some View {
        if reviewing {
            Text("Share this session’s generated summaries for 10 minutes on the same Wi-Fi network. Only the phone that scans the code can read them. You can share one saved article at a time from Links. Leaving this session or switching away from Vapor stops sharing.")
                .font(VaporFont.reading(12)).fixedSize(horizontal: false, vertical: true)
            Button("Allow summary sharing", action: allow)
                .accessibilityIdentifier("vapor.history.allow")
        } else {
            if let failure {
                Text(failure.rawValue)
                    .font(VaporFont.reading(12)).foregroundStyle(VaporTheme.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("vapor.history.failure")
            }
            Button("Share summaries with iPhone…", action: review)
                .accessibilityIdentifier("vapor.history.share")
        }
    }
}

/// A dedicated consent for this trail, separate from the legacy cloud relay.
/// The host rechecks the live selection before and after each local read.
/// spec[impl session.content.relay-opt-in] spec[impl session.live.revocation]
struct ShareChapterHistory: View {
    let selection: NearbyChapterSelection
    private var store: PoolStore { selection.store }
    private var request: SessionChapterRequest { selection.request }

    private struct Review {
        let id = UUID()
        let generation: UInt64
    }
    @State private var review: Review?
    @State private var failure: ChapterShareOffer.Failure?
    @State private var image: CGImage?
    @State private var host: NearbyHistoryHost?
    @State private var attempt: UUID?
    @State private var access: SharedChapterAccess?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let image {
                Text("Open this session on your iPhone and choose Read summaries. Tap the code in the iPhone viewfinder within two minutes.")
                    .font(VaporFont.reading(12))
                Image(decorative: image, scale: 1)
                    .interpolation(.none).resizable().scaledToFit().frame(maxWidth: 180)
                    .padding(16).background(.white).accessibilityLabel("One-time summary code")
            } else if host != nil {
                Text(sharedItems).font(VaporFont.bold(12))
            } else if attempt != nil {
                Text("Checking summary access…").font(VaporFont.regular(12))
            } else {
                ChapterShareOffer(failure: failure, reviewing: review != nil, review: {
                    guard review == nil else { return }
                    review = Review(generation: store.connectionGeneration)
                }, allow: { [review] in
                    if let review { allow(review) }
                })
            }
            if let review {
                Button(host == nil ? "Cancel" : "Stop sharing") {
                    if self.review?.id == review.id { stop() }
                }
                .accessibilityIdentifier("vapor.history.stop")
            }
        }
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
        .foregroundStyle(VaporTheme.ink)
        .privacySensitive()
        .task(id: attempt) {
            guard let attempt else { return }
            await start(attempt)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in stop() }
        .onDisappear { stop() }
    }

    private var sharedItems: String {
        if store.nearbyFiles.folder != nil { return "Sharing summaries and one folder" }
        if store.nearbyFiles.offer != nil { return "Sharing summaries and one file preview" }
        return store.nearbyReading.offer == nil ? "Sharing summaries with iPhone" : "Sharing summaries and one saved link"
    }

    private func allow(_ offer: Review) {
        guard review?.id == offer.id, attempt == nil else { return }
        guard (try? selected(offer.generation)) != nil else { stop(.ended); return }
        attempt = offer.id
        access = selection.replaceAccess { if attempt == offer.id { stop() } }
    }

    private func stop(_ failure: ChapterShareOffer.Failure? = nil) {
        if let attempt {
            store.nearbyReading.detach(attempt)
            store.nearbyFiles.detach(attempt)
        }
        attempt = nil
        access?.revoke()
        access = nil
        image = nil
        review = nil
        self.failure = failure
        host?.onClose = nil
        host?.close()
        host = nil
    }

    private func selected(_ generation: UInt64) throws -> TaskRecord {
        try selection.selected(generation)
    }

    private func start(_ visit: UUID) async {
        guard let review, review.id == visit, let grant = access else { return }
        let generation = review.generation
        do {
            @MainActor func validate() throws -> TaskRecord {
                guard attempt == visit, access === grant,
                      store.chapterAccess === grant, selection.model.chapterAccess === grant else { throw CancellationError() }
                return try selected(generation)
            }
            let check = try await ChapterShareCheck.run(validate: validate, binding: {
                guard let token = store.cloudToken else { throw CocoaError(.fileReadNoPermission) }
                return try await selection.scope.binding(owner: store.client.fetchCurrentDeviceUserId(token: token))
            }, read: { try await SessionChapterPanel.read(request) })
            _ = try validate()
            guard case let .ready(binding, trail) = check else { stop(.noSummary); return }
            var prior: SharedChapterHistory?
            let sharing = try NearbyHistoryHost(binding: binding) { first in
                let selectedTask = try selected(generation)
                guard attempt == visit else { throw CocoaError(.fileReadNoPermission) }
                let subject = FieldSubject(selectedTask, mode: .local(.defaultLocal), hosts: store.state.hosts)
                if let first, prior?.acceptsTabs == true, NearbyReading.Offer.isArticle(first) {
                    guard let shown = prior?.reading, shown == store.nearbyReading.offer else { return Data() }
                    guard permitsLink(visit, subject, selectedTask) else {
                        store.nearbyReading.withdraw(shown)
                        return Data()
                    }
                    let block = await store.nearbyReading.frame(first, visit: visit)
                    let row = try selected(generation)
                    guard attempt == visit, !Task.isCancelled else { throw CancellationError() }
                    guard permitsLink(visit, subject, row), store.nearbyReading.offer == shown else {
                        store.nearbyReading.withdraw(shown)
                        return Data()
                    }
                    return block
                }
                if let first, prior?.acceptsTabs == true, NearbyFilePreview.Offer.matches(first) {
                    let block = await store.nearbyFiles.frame(first, visit: visit)
                    _ = try selected(generation)
                    guard !Task.isCancelled, attempt == visit else { throw CancellationError() }
                    return block
                }
                guard first.map({ prior?.permits($0) == true }) ?? true else {
                    throw CocoaError(.fileReadNoPermission)
                }
                var query = request
                query.expand = first
                guard let page = try await SessionChapterPanel.read(query), !Task.isCancelled,
                      attempt == visit, SessionIdentity.same(page.trailSessionID, trail) else {
                    throw CocoaError(.fileReadNoPermission)
                }
                let row = try selected(generation)
                var result = try SharedChapterHistory(page, prompt: row.prompt, input: grant.input)
                if result.acceptsTabs, permitsLink(visit, subject, row) {
                    if store.nearbyReading.offer != nil {
                        let link = await store.nearbyReading.confirmed(visit: visit)
                        let current = try selected(generation)
                        guard attempt == visit, !Task.isCancelled else { throw CancellationError() }
                        if permitsLink(visit, subject, current), store.nearbyReading.offer == link {
                            result.reading = link
                        } else if let link {
                            store.nearbyReading.withdraw(link)
                        }
                    }
                } else {
                    store.nearbyReading.detach(visit)
                }
                if result.acceptsTabs, result.reading == nil,
                   store.nearbyFiles.connection(for: subject) == visit {
                    if store.nearbyFiles.folder != nil {
                        result.folder = await store.nearbyFiles.confirmedFolder(visit: visit)
                    } else {
                        result.preview = await store.nearbyFiles.confirmed(visit: visit)
                    }
                    _ = try selected(generation)
                    guard !Task.isCancelled, attempt == visit else { throw CancellationError() }
                } else {
                    store.nearbyFiles.endFolder(visit: visit)
                }
                prior = result
                return try result.encode()
            }
            guard let code = sharing.code, let picture = Self.render(code) else {
                sharing.close()
                throw CocoaError(.fileReadUnknown)
            }
            sharing.onOpen = {
                guard attempt == visit, let task = try? selected(generation) else { return }
                image = nil
                let subject = FieldSubject(task, mode: .local(.defaultLocal), hosts: store.state.hosts)
                store.nearbyReading.attach(visit, subject: subject)
                if store.daemonFeatures?.features.contains("files-preview-person-v1") == true {
                    var open: NearbyFilePreview.Publisher.OpenFolder?
                    if let host = subject.host, store.daemonFeatures?.features.contains("files-directory-person-v1") == true,
                       (try? CloudHostLinker.requirePerson()) != nil {
                        open = { directory in
                            try FolderVisitCommand(directory: directory, host: host) {
                                _ = try authorizedFileRow(visit, generation, subject, feature: "files-directory-person-v1")
                            }
                        }
                    }
                    store.nearbyFiles.attach(visit, subject: subject, folder: open) { file, index in
                        try await preview(file, index: index, visit: visit, generation: generation, subject: subject)
                    }
                }
            }
            sharing.onClose = { if attempt == visit { stop(.ended) } }
            image = picture
            host = sharing
        } catch {
            if !Task.isCancelled, attempt == visit { stop(.ended) }
        }
    }

    private func permitsLink(_ visit: UUID, _ subject: FieldSubject, _ task: TaskRecord) -> Bool {
        store.nearbyReading.connection(for: subject) == visit
            && subject == FieldSubject(task, mode: .local(.defaultLocal), hosts: store.state.hosts)
            && subject.permits(.local(.defaultLocal), projects: store.state.projects)
            && store.daemonFeatures?.features.contains("links-v1") == true
    }

    /// Only the person can authorize a host check. An agent's pinned tab,
    /// the previous preview or the nearby summary grant cannot read a file.
    private func authorizedFileRow(_ visit: UUID, _ generation: UInt64, _ subject: FieldSubject,
                                   feature: String = "files-preview-person-v1") throws -> TaskRecord {
        let row = try selected(generation)
        guard !Task.isCancelled, attempt == visit, store.nearbyReading.offer == nil,
              store.nearbyFiles.connection(for: subject) == visit,
              store.daemonFeatures?.features.contains(feature) == true,
              subject == FieldSubject(row, mode: .local(.defaultLocal), hosts: store.state.hosts),
              subject.permits(.local(.defaultLocal), projects: store.state.projects) else { throw CancellationError() }
        try CloudHostLinker.requirePerson()
        return row
    }

    private func preview(_ file: NearbyFilePreview.Selection, index: Int?, visit: UUID,
                         generation: UInt64, subject: FieldSubject) async throws -> Data {
        let query = try file.command(for: authorizedFileRow(visit, generation, subject), index: index)
        let bytes = try await CloudHostLinker.runInstalledCLI(arguments: ["files", "preview", "--stdin"],
            input: query, endpoint: .defaultLocal, timeout: .seconds(6))
        _ = try authorizedFileRow(visit, generation, subject)
        return bytes
    }

    static func render(_ code: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(code.utf8)
        guard let image = filter.outputImage else { return nil }
        return CIContext().createCGImage(image, from: image.extent)
    }
}
