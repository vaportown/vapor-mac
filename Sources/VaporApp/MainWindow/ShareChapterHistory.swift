// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI
import VaporMacCore
import VaporTabLink
import VaporUI

/// A dedicated consent for this trail, separate from the legacy cloud relay.
/// The host rechecks the live selection before and after each local read.
/// spec[impl session.content.relay-opt-in] spec[impl session.live.revocation]
struct ShareChapterHistory: View {
    let store: PoolStore
    let model: MainWindowModel
    let scope: SharedChapterScope
    let request: SessionChapterRequest
    let current: @MainActor () -> Bool

    @State private var reviewing = false
    @State private var failed = false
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
                Text("Sharing summaries with iPhone").font(VaporFont.bold(12))
            } else if attempt != nil {
                Text("Checking summary access…").font(VaporFont.regular(12))
            } else if reviewing {
                Text("Share this session’s generated summaries for 10 minutes on the same Wi-Fi network. Only the phone that scans the code can read them. Leaving this session or switching away from Vapor stops sharing.")
                    .font(VaporFont.reading(12)).fixedSize(horizontal: false, vertical: true)
                Button("Allow summary sharing") { attempt = UUID() }
                    .accessibilityIdentifier("vapor.history.allow")
            } else {
                if failed {
                    Text("Sharing ended. Check both devices use the same vapor.town account and local network, then create a new code.")
                        .font(VaporFont.reading(12)).foregroundStyle(VaporTheme.inkMuted)
                }
                Button("Share summaries with iPhone…") { reviewing = true }
                    .accessibilityIdentifier("vapor.history.share")
            }
            if reviewing {
                Button(host == nil ? "Cancel" : "Stop sharing") { stop() }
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

    private func stop(failed: Bool = false) {
        attempt = nil
        access = nil
        image = nil
        reviewing = false
        self.failed = failed
        host?.onClose = nil
        host?.close()
        host = nil
    }

    private func selected(_ generation: UInt64) throws -> TaskRecord {
        guard NSApp.isActive, current(), store.canReadLocalChapters, store.isMainWindowOpen,
              store.isSignedInToCloud, store.connectionGeneration == generation, store.sessionsCurrent,
              !store.selectionNeedsSessionList, !store.state.subscriptionRequired,
              SessionIdentity.same(request.hostID, store.confirmedApprovalHost),
              let row = scope.resolve(in: store.state),
              SessionChapterRequest(task: row, features: store.daemonFeatures, local: true) == request
        else { throw CocoaError(.fileReadNoPermission) }
        return row
    }

    private func start(_ visit: UUID) async {
        let generation = store.connectionGeneration
        do {
            _ = try selected(generation)
            store.chapterAccess?.revoke()
            let grant = SharedChapterAccess(scope: scope) { if attempt == visit { stop() } }
            access = grant
            store.chapterAccess = grant
            model.chapterAccess = grant
            guard let token = store.cloudToken else { throw CocoaError(.fileReadNoPermission) }
            let binding = try await scope.binding(owner: store.client.fetchCurrentDeviceUserId(token: token))
            guard !Task.isCancelled, attempt == visit else { return }
            _ = try selected(generation)
            guard let page = try await SessionChapterPanel.read(request), page.source == .summaries,
                  page.latestTurn != nil else { throw CocoaError(.fileReadNoPermission) }
            let trail = page.trailSessionID
            guard !Task.isCancelled, attempt == visit else { return }
            _ = try selected(generation)
            var prior: SharedChapterHistory?
            let sharing = try NearbyHistoryHost(binding: binding) { first in
                _ = try selected(generation)
                guard attempt == visit, first.map({ prior?.permits($0) == true }) ?? true else {
                    throw CocoaError(.fileReadNoPermission)
                }
                var query = request
                query.expand = first
                guard let page = try await SessionChapterPanel.read(query), !Task.isCancelled,
                      attempt == visit, SessionIdentity.same(page.trailSessionID, trail) else {
                    throw CocoaError(.fileReadNoPermission)
                }
                let row = try selected(generation)
                let result = try SharedChapterHistory(page, prompt: row.prompt)
                prior = result
                return try result.encode()
            }
            guard let code = sharing.code, let picture = Self.render(code) else {
                sharing.close()
                throw CocoaError(.fileReadUnknown)
            }
            sharing.onOpen = { if attempt == visit { image = nil } }
            sharing.onClose = { if attempt == visit { stop(failed: true) } }
            image = picture
            host = sharing
        } catch {
            if !Task.isCancelled, attempt == visit { stop(failed: true) }
        }
    }

    private static func render(_ code: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(code.utf8)
        guard let image = filter.outputImage else { return nil }
        return CIContext().createCGImage(image, from: image.extent)
    }
}
