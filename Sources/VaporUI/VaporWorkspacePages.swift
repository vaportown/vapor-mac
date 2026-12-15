// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

/// The menu is visible when this device has more than the standard Forum page.
struct VaporWorkspacePages<Forum: View>: View {
    let client: VaporClient?
    let hostId: String?
    @Binding var handoff: WorkspacePageHandoff?
    @ViewBuilder let forum: (InstalledWorkspacePage, WorkspacePageCatalog.Origin) -> Forum

    init(client: VaporClient?, hostId: String?, handoff: Binding<WorkspacePageHandoff?>,
         @ViewBuilder forum: @escaping (InstalledWorkspacePage, WorkspacePageCatalog.Origin) -> Forum) {
        self.client = client
        self.hostId = hostId
        self._handoff = handoff
        self.forum = forum
    }

    private var menu = VaporPageMenu("workspace-pages")
    @State private var catalog = WorkspacePageCatalog.bundled
    @State private var selected: InstalledWorkspacePage = .forum
    @Environment(\.scenePhase) private var scene
    @State private var refresh = 0
    @State private var missingPage = false
    @State private var result: (Request, VaporViewNode)?
    @State private var failure: (Request, String)?
    @State private var discovered: Source?
    private struct Source: Equatable {
        let mode: RelayConnectionMode?
        let host: Data?
        let refresh: Int
    }
    private struct HandoffRequest: Equatable {
        let catalogSource: Source?
        let pending: WorkspacePageHandoff?
    }
    private struct Request: Equatable {
        let source: Source
        let page: InstalledWorkspacePage
        let origin: WorkspacePageCatalog.Origin
    }

    var body: some View {
        let source = Source(mode: client?.mode, host: hostId.map { Data($0.utf8) }, refresh: refresh)
        // A catalog check on the same Mac must not unmount its open reader.
        let current = client != nil && discovered?.mode == source.mode && discovered?.host == source.host ? catalog : .bundled
        let pages = current.pages
        let page = pages.contains(selected) ? selected : current.forum
        let request = Request(source: source, page: page, origin: current.origin)
        VStack(spacing: 0) {
            if missingPage {
                HStack {
                    Text("This page is unavailable on this device. Review its extension in Settings.")
                        .font(VaporFont.regular(12))
                    Button("Dismiss") { missingPage = false }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                }.padding(12)
            }
            if pages.count > 1 {
                HStack {
                    VaporMenuTrigger(id: menu.id, coordinator: menu.coordinator, accessibilityId: "vapor.workspace.pages", items: {
                        pages.map { entry in
                            VaporMenuItem(id: entry.id, title: entry.title, subtitle: entry.pluginId, isSelected: entry.id == page.id) {
                                selected = entry
                            }
                        }
                    }) { _, _ in
                        HStack(spacing: 6) {
                            Text(page.title).font(VaporFont.bold(12)).lineLimit(1)
                            VaporGlyphIcon(glyph: .chevronDown, size: 11)
                        }
                    }
                    Spacer()
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
                VaporHairline(subtle: true)
            }

            if page == current.forum { forum(page, current.origin) }
            else if let result, result.0 == request {
                VaporSmoothScrollView {
                    VaporSlotRenderer(node: result.1, onAction: { action in
                        guard action.hasPrefix("workspace.page.") else { return }
                        let next = String(action.dropFirst("workspace.page.".count))
                        if let nextPage = pages.first(where: { $0.id == next }) { selected = nextPage }
                    }) { Text("This page is empty.").font(VaporFont.regular(12)) }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(16)
                }
            } else if let failure, failure.0 == request {
                VStack(alignment: .leading, spacing: 8) {
                    Text(failure.1).font(VaporFont.regular(12))
                    Button("Retry") { refresh &+= 1 }.buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                }.padding(16)
            } else { ProgressView().controlSize(.small).padding(16) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .overlay { menu.overlay }
        .onDisappear { menu.dismiss() }
        .onChange(of: pages) { _, _ in menu.dismiss() }
        .coordinateSpace(name: "vaporPanel")
        .onChange(of: scene) { _, phase in if phase == .active { refresh &+= 1 } }
        .onReceive(NotificationCenter.default.publisher(for: .vaporDeviceExtensionsChanged)) { _ in refresh &+= 1 }
        .task(id: source) {
            guard let client else {
                // Keep a link received during wake until this Mac returns its current pages.
                discovered = nil
                return
            }
            do {
                let loaded = try await loadCatalog(client)
                if !Task.isCancelled {
                    catalog = loaded
                    if !loaded.pages.contains(selected) { selected = loaded.forum }
                    discovered = source
                }
            } catch {
                if !Task.isCancelled { catalog = .bundled; discovered = source }
            }
        }
        .task(id: HandoffRequest(catalogSource: discovered, pending: handoff)) {
            guard let handoff, let client, discovered == source else { return }
            defer { self.handoff = nil }
            guard handoff.mode == client.mode else { return }
            if let pinnedHost = handoff.link.hostID {
                guard SessionIdentity.same(pinnedHost, hostId), !client.mode.isLocalLoopback || current.origin == .loopback else {
                    missingPage = true
                    return
                }
            } else if !client.mode.isLocalLoopback { return }
            if let page = handoff.link.resolve(in: current) { selected = page; missingPage = false }
            else { selected = .forum; missingPage = true }
        }
        .task(id: discovered == source ? request : nil) {
            guard discovered == source, page != current.forum, let client else { return }
            do {
                let hostId = hostId
                let node = try await current.render(page, host: { descriptor in
                    try await client.workspacePage(descriptor, hostId: hostId)
                }, device: { descriptor in
                    try await Task.detached(priority: .userInitiated) {
                        try VaporAppCoreBridge.deviceRuntime(for: client.mode).renderWorkspacePage(descriptor)
                    }.value
                })
                if !Task.isCancelled { result = (request, node); failure = nil }
            } catch {
                if !Task.isCancelled { result = nil; failure = (request, error.localizedDescription) }
            }
        }
    }

    private func loadCatalog(_ client: VaporClient) async throws -> WorkspacePageCatalog {
        let host: (@Sendable () async throws -> [InstalledWorkspacePage])?
        #if os(macOS)
        let hostId = hostId
        if client.mode.isLocalLoopback { host = { try await client.installedWorkspacePages(hostId: hostId) } }
        else { host = nil }
        #else
        host = nil
        #endif
        return try await WorkspacePageCatalog.load(host: host, device: {
            try await Task.detached(priority: .userInitiated) {
                try VaporAppCoreBridge.deviceRuntime(for: client.mode).installedWorkspacePages()
            }.value
        })
    }
}
