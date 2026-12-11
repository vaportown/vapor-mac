// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

extension PoolStore {
    /// Inspecting the menu in a preview or through another connection cannot start
    /// the installed local-person client. The CLI rechecks the selected host and
    /// capability when each read or explicitly confirmed answer runs.
    var notificationForms: NotificationFormAccess? {
        guard allowConnections, usesManagedHostEndpoint, isConnected, !state.subscriptionRequired,
              let features = daemonFeatures, features.features.contains("local-notification-answer-v1"),
              let host = features.host, state.hosts.count == 1, state.hosts[0].online,
              host.utf8.elementsEqual(state.hosts[0].hostId.utf8) else { return nil }
        return Self.localNotificationForms(host: host)
    }

    static func localNotificationForms(host: String) -> NotificationFormAccess {
        struct Host: Encodable { let host_id: String }
        let binding = Host(host_id: host)
        @Sendable func read<T: Decodable & Sendable>(_ args: [String], _ body: Data, as type: T.Type) async throws -> T {
            let bytes = try await CloudHostLinker.runInstalledCLI(arguments: ["notification", "form"] + args + ["--stdin"],
                                                                   input: body, endpoint: .defaultLocal)
            guard bytes.count <= 96 * 1024 else { throw CocoaError(.fileReadCorruptFile) }
            return try JSONDecoder().decode(type, from: bytes)
        }
        return NotificationFormAccess(host: host, mountID: host, surface: "mac", receiptKey: { bytes in NotificationFormAccess.deviceReceiptKey(defaults: .standard)(bytes) }, list: {
            try await read(["list"], JSONEncoder().encode(binding), as: NotificationFormList.self)
        }, show: { id in
            guard NotificationFormRecord.validID(id) else { throw CocoaError(.fileReadCorruptFile) }
            return try await read(["show", id], JSONEncoder().encode(binding), as: NotificationFormRecord.self)
        }, answer: { id, submission in
            guard NotificationFormRecord.validID(id), host.utf8.elementsEqual(submission.host_id.utf8) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return try await read(["answer", id], JSONEncoder().encode(submission), as: NotificationFormRecord.self)
        })
    }
}

/// Person opens this sheet from the normal menubar. No notification or answer is
/// issued by mounting the sheet or consulting its host-backed list.
@MainActor
struct NeedsYouForms: View {
    let access: NotificationFormAccess
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var listed: NotificationFormList?
    @State private var unavailable = false
    @State private var selected: String?
    @State private var refresh = UUID()
    @State private var scroll = VaporScrollController()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Needs You").font(VaporFont.bold(18))
                Spacer()
                Button("Done") { dismiss() }
            }
            if let selected {
                Button("All requests") { self.selected = nil; clear() }
                NotificationFormView(access: access, notificationID: selected)
            } else if let listed {
                if listed.items.isEmpty { Text("No requests in the latest host records.") }
                if listed.limited { Text("Showing requests from the latest 32 records.").foregroundStyle(VaporTheme.inkMuted) }
                VaporSmoothScrollView(controller: scroll) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(listed.items) { item in
                            Button { selected = item.id; self.listed = nil; refresh = UUID() } label: {
                                VStack(alignment: .leading) {
                                    Text(item.title)
                                    if let mission = item.mission_id { Text("Mission " + mission).font(VaporFont.regular(11)) }
                                    else if let session = item.session_id { Text(session).font(VaporFont.regular(11)) }
                                }
                            }.accessibilityIdentifier("notification-row-" + item.id)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            } else { Text(unavailable ? "Requests unavailable." : "Checking the host…") }
            if selected == nil { Button("Refresh") { clear() } }
        }.padding(12).frame(minWidth: 280, idealWidth: 440, minHeight: 220, idealHeight: 430)
        .background(VaporTheme.panelBg).foregroundStyle(VaporTheme.ink)
        .task(id: refresh) {
            guard scene != .background, selected == nil, let list = access.list else { return }
            let key = refresh
            while !Task.isCancelled {
                do {
                    let current = try await list()
                    guard key == refresh, !Task.isCancelled else { return }
                    listed = current
                    unavailable = false
                } catch {
                    guard key == refresh, !Task.isCancelled else { return }
                    listed = nil
                    unavailable = true
                }
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
        .onChange(of: scene) { _, phase in if phase == .active || phase == .background { clear() } }
        .onDisappear { clear() }
    }

    private func clear() { listed = nil; unavailable = false; refresh = UUID() }
}

@MainActor
struct NeedsYouFormsButton: View {
    let access: NotificationFormAccess
    @State private var visible = false
    var body: some View {
        Button("Review Needs You requests…") { visible = true }
            .buttonStyle(VaporActionButtonStyle(compact: true))
            .accessibilityIdentifier("notification-forms-open")
            .sheet(isPresented: $visible) { NeedsYouForms(access: access) }
    }
}
