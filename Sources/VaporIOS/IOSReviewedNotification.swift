// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CryptoKit
import SwiftUI
import VaporMacCore
import VaporUI

/// Cold entry for one approved device grant. No workspace or notification collection is mounted.
struct IOSReviewedNotification: View {
    private static let saved = KeychainTokenStore(service: "town.vapor.reviewed-notification", account: "locator")
    let returnToWorkspace: () -> Void

    private struct Pick: Identifiable {
        let id = UUID()
        let principal: Data
    }

    @Environment(\.scenePhase) private var scene
    @State private var access: PairedNotificationAccess?
    @State private var message: String?
    @State private var pick: Pick?
    @State private var intent: UUID?
    @State private var work: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if scene == .active {
                Text("Reviewed Needs You request").font(IOSType.title).accessibilityAddTraits(.isHeader)
                if let access {
                    PairedNotificationFormView(access: access)
                } else {
                    Text(message ?? "Choose the request file issued by your Mac for this phone.")
                        .font(IOSType.body).foregroundStyle(VaporTheme.inkMuted)
                }
                Button("Choose request file") { choose() }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary))
                Button("Return to workspace") {
                    invalidate()
                    returnToWorkspace()
                }
                .buttonStyle(VaporActionButtonStyle(variant: .secondary))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(IOSMetric.gutter)
        .background(VaporTheme.panelBg).foregroundStyle(VaporTheme.ink)
        .reviewedDocumentPicker(selection: $pick, finish: finish)
        .vaporAppearance()
        .onAppear { if scene == .active { reopen() } }
        .onChange(of: scene) { _, phase in
            if phase == .active { if intent == nil { reopen() } }
            else {
                access = nil
                message = nil
                if phase == .background { cancelPick() }
            }
        }
        .onDisappear { if pick == nil { invalidate() } }
    }

    private static func principal() -> Data? {
        KeychainTokenStore().load().map { Data(SHA256.hash(data: Data($0.utf8))) }
    }

    private func choose() {
        guard scene == .active, pick == nil else { return }
        cancelPick()
        guard let principal = Self.principal() else {
            message = "Sign in to this phone’s Vapor account to open a request."
            return
        }
        let next = Pick(principal: principal)
        intent = next.id
        pick = next
    }

    private func finish(_ selection: Pick, file: URL?) {
        guard intent == selection.id else { return }
        pick = nil
        guard let file, scene != .background, Self.principal() == selection.principal else {
            cancelPick()
            return
        }
        access = nil
        message = nil
        Self.saved.delete()
        work = Task {
            do {
                let bytes = try await Task.detached {
                    try IOSReviewedSessions.readLocator(file) { input in
                        (try? PairedNotificationLocator.read(input)) == nil ? nil : input
                    }
                }.value
                guard !Task.isCancelled, intent == selection.id, Self.principal() == selection.principal else { return }
                try Self.saved.save(token: String(decoding: bytes, as: UTF8.self))
                intent = nil
                if scene == .active { reopen() }
            } catch {
                guard !Task.isCancelled, intent == selection.id else { return }
                intent = nil
                message = "Couldn’t open this device’s request."
            }
        }
    }

    private func reopen() {
        access = nil
        message = nil
        do {
            guard let locator = try Self.saved.loadIfAvailable() else { return }
            access = try PairedNotificationDevice.open(locatorJSON: Data(locator.utf8))
        } catch {
            message = "Request unavailable for the current device."
        }
    }

    private func cancelPick() {
        intent = nil
        pick = nil
        work?.cancel()
        work = nil
    }

    private func invalidate() {
        access = nil
        message = nil
        cancelPick()
    }
}
