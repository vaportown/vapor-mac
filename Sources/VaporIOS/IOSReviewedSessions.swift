// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import CryptoKit
import SwiftUI
import UniformTypeIdentifiers
import VaporMacCore
import VaporUI

/// A reader launch never constructs the workspace store. Only the public locator survives relaunch.
struct IOSReviewedSessions: View {
    private static let modeKey = "vapor.sessions.reviewed-mode"
    static var isSelected: Bool {
        get { UserDefaults.standard.bool(forKey: Self.modeKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.modeKey) }
    }
    private static let saved = KeychainTokenStore(service: "town.vapor.sessions", account: "paired-locator")
    let returnToWorkspace: () -> Void
    @Environment(\.scenePhase) private var phase
    @State private var locator: Data?
    @State private var scope = UUID()
    @State private var menus = VaporOverlayCoordinator()
    private struct Pick: Identifiable {
        let selection: ReviewedLocatorImport.Pick
        var id: UUID { selection.id }
        let locator: Data?
    }
    @State private var pick: Pick?
    @State private var reader = ReviewedLocatorImport()
    @State private var message: String?
    @State private var importTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if let locator, phase == .active {
                    ScopedSessionsView(scopeID: scope) { mount in
                        guard let bearer = KeychainTokenStore().load() else { throw ReaderError.unavailable }
                        return try ScopedSessionsReaders.paired(locatorJSON: locator, deviceBearer: bearer, mount: mount)
                    }
                } else if phase == .active {
                    VStack(spacing: 14) {
                        Text("Reviewed Sessions").font(IOSType.title).accessibilityAddTraits(.isHeader)
                        Text(message ?? "Choose the Sessions view file issued by your Mac for this device.")
                            .font(IOSType.reading).foregroundStyle(VaporTheme.inkMuted).multilineTextAlignment(.center)
                        Button("Choose view file") { choose() }
                            .buttonStyle(VaporActionButtonStyle(variant: .secondary))
                    }
                    .padding(IOSMetric.gutter)
                } else {
                    Color.clear.accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if locator != nil, let message, phase == .active {
                Text(message).font(IOSType.reading).accessibilityIdentifier("reviewed-document-error")
            }
            VaporHairline()
            VaporMenuTrigger(id: "reviewed-session-options", coordinator: menus, items: {
                var items = [VaporMenuItem(id: "choose", title: "Choose view file") { choose() }]
                if locator != nil {
                    items.append(VaporMenuItem(id: "forget", title: "Forget view") {
                        clear()
                        Self.saved.delete()
                    })
                }
                items.append(VaporMenuItem(id: "workspace", title: "Return to workspace") {
                    clear()
                    returnToWorkspace()
                })
                return items
            }) { _, _ in
                HStack {
                    Text("View options").font(IOSType.bodyBold)
                    Spacer()
                    VaporGlyphIcon(glyph: .chevronDown, size: 12)
                }
                .padding(.horizontal, IOSMetric.gutter)
                .frame(minHeight: IOSMetric.touch).contentShape(Rectangle())
            }
        }
        .background(VaporTheme.panelBg)
        .foregroundStyle(VaporTheme.ink)
        .overlay { VaporMenuOverlayHost(coordinator: menus) }
        .reviewedDocumentPicker(selection: $pick, finish: finish)
        .vaporAppearance()
        .tint(VaporTheme.accent)
        .onAppear {
            reader.active = phase == .active
            if let saved = Self.saved.load() { locator = ReviewedLocatorImport.sessions(Data(saved.utf8)) }
        }
        .onDisappear { if pick == nil { clear() } }
        .onChange(of: phase) { _, current in
            reader.active = current == .active
            if current != .active { scope = UUID() }
            if current == .background { cancelImport() }
        }
    }

    private func choose() {
        guard phase == .active, pick == nil else { return }
        cancelImport()
        guard let device = Self.deviceWitness() else {
            message = "Couldn’t read the device sign-in. Unlock your phone and try again."
            return
        }
        pick = Pick(selection: reader.begin(principal: device), locator: locator)
    }

    private static func deviceWitness() -> Data? {
        // A signed-out phone can import the public locator. Opening the
        // host reader requires its own sign-in. A locked store cancels the pick.
        do {
            guard let token = try KeychainTokenStore().loadIfAvailable() else { return Data() }
            return Data(SHA256.hash(data: Data(token.utf8)))
        } catch { return nil }
    }

    private func finish(_ selected: Pick, file: URL?) {
        guard reader.intent == selected.id else { return }
        pick = nil
        guard let file, locator == selected.locator,
              reader.current(selected.selection, principal: Self.deviceWitness) else { cancelImport(); return }
        message = nil
        importTask = Task {
            let outcome = await reader.replace(selected.selection, principal: Self.deviceWitness, read: {
                try await ReviewedLocatorImport.read(file)
            }, admit: ReviewedLocatorImport.sessions, save: Self.saved.save(token:))
            switch outcome {
            case .saved(let data):
                scope = UUID()
                locator = data
            case .failed: message = "Couldn’t open this paired Sessions view. Choose another view file."
            case .discarded: break
            }
        }
    }

    private func cancelImport() {
        reader.cancel()
        pick = nil
        importTask?.cancel()
        importTask = nil
    }

    private func clear() {
        scope = UUID()
        cancelImport()
        locator = nil
        message = nil
    }

    private enum ReaderError: Error { case unavailable }
}
