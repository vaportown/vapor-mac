// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CryptoKit
import Darwin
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
    private enum Document { case locator, layout, fuel }
    private struct Pick: Identifiable {
        let id = UUID()
        let document: Document
        let locator: Data?
        let device: Data?
    }
    @State private var pick: Pick?
    @State private var currentPick: UUID?
    @State private var fuelEdition: UInt64?
    @State private var fuelReader: ScopedFuelReader?
    @State private var layout: ScopedSessionsLayoutSource = .shipped
    @State private var message: String?
    @State private var importTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if let locator, phase == .active {
                    if let fuelEdition {
                        ScopedFuelView(instance: scope, revision: fuelEdition, approvedReader: fuelReader,
                                       chooseSource: { choose(.fuel) }, restore: { returnToTable() })
                    } else {
                        ScopedSessionsView(scopeID: scope, initialLayout: layout,
                                           layoutPicker: ScopedSessionsLayoutPicker(choose: { choose(.layout) }, restore: {
                                               layout = .shipped
                                               message = nil
                                           }, showFuel: { revision in
                                               fuelReader = nil
                                               fuelEdition = revision
                                           })) { mount in
                            guard let bearer = KeychainTokenStore().load() else { throw ReaderError.unavailable }
                            return try ScopedSessionsReaders.paired(locatorJSON: locator, deviceBearer: bearer, mount: mount)
                        }
                    }
                } else if phase == .active {
                    VStack(spacing: 14) {
                        Text("Reviewed Sessions").font(IOSType.title).accessibilityAddTraits(.isHeader)
                        Text(message ?? "Choose the Sessions view file issued by your Mac for this device.")
                            .font(IOSType.body).foregroundStyle(VaporTheme.inkMuted).multilineTextAlignment(.center)
                        Button("Choose view file") { choose(.locator) }
                            .buttonStyle(VaporActionButtonStyle(variant: .secondary))
                    }
                    .padding(IOSMetric.gutter)
                } else {
                    Color.clear.accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if locator != nil, let message, phase == .active {
                Text(message).font(IOSType.body).accessibilityIdentifier("reviewed-document-error")
            }
            VaporHairline()
            VaporMenuTrigger(id: "reviewed-session-options", coordinator: menus, items: {
                var items = [VaporMenuItem(id: "choose", title: "Choose view file") { choose(.locator) }]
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
        .sheet(item: $pick, onDismiss: { if importTask == nil { currentPick = nil } }) { selected in
            IOSReviewedDocumentPicker(contentTypes: selected.document == .fuel ? [.json, .data] : [.json]) { file in finish(selected, file: file) }
                .ignoresSafeArea()
        }
        .vaporAppearance()
        .tint(VaporTheme.accent)
        .onAppear {
            if let saved = Self.saved.load() { locator = Self.admitted(Data(saved.utf8)) }
        }
        .onDisappear { if pick == nil { clear() } }
        .onChange(of: phase) { _, current in
            if current != .active { scope = UUID() }
            if current == .background { cancelImport() }
        }
    }

    private func choose(_ document: Document) {
        guard phase == .active, pick == nil else { return }
        cancelImport()
        let selected = Pick(document: document, locator: locator, device: Self.deviceWitness())
        currentPick = selected.id
        pick = selected
    }

    private static func deviceWitness() -> Data? {
        KeychainTokenStore().load().map { Data(SHA256.hash(data: Data($0.utf8))) }
    }

    private func stillCurrent(_ selected: Pick, locator expected: Data?) -> Bool {
        currentPick == selected.id && locator == expected && Self.deviceWitness() == selected.device
    }

    private func finish(_ selected: Pick, file: URL?) {
        guard currentPick == selected.id else { return }
        pick = nil
        guard let file, stillCurrent(selected, locator: selected.locator), phase != .background else { cancelImport(); return }
        if selected.document == .locator {
            locator = nil
            scope = UUID()
            layout = .shipped
            returnToTable()
            Self.saved.delete()
        }
        let expected = locator
        if selected.document == .fuel { fuelReader = nil }
        message = nil
        importTask = Task {
            do {
                switch selected.document {
                case .locator:
                    let data = try await Task.detached { try Self.read(file) }.value
                    guard !Task.isCancelled, stillCurrent(selected, locator: expected) else { return }
                    try Self.saved.save(token: String(decoding: data, as: UTF8.self))
                    layout = .shipped
                    scope = UUID()
                    locator = data
                case .fuel:
                    guard let sessions = selected.locator, fuelEdition != nil else { throw ReaderError.unavailable }
                    let reader = try await Task.detached {
                        try ScopedFuelReaders.paired(sessions: sessions, fuel: file) { KeychainTokenStore().load() }
                    }.value
                    guard !Task.isCancelled, stillCurrent(selected, locator: expected), fuelEdition != nil else { return }
                    fuelReader = reader
                case .layout:
                    let table = try await ScopedSessionsLayoutSource.file(file).load()
                    guard !Task.isCancelled, stillCurrent(selected, locator: expected) else { return }
                    layout = .document(try JSONEncoder().encode(table))
                }
            } catch {
                guard !Task.isCancelled, stillCurrent(selected, locator: expected) else { return }
                switch selected.document {
                case .locator: message = "Couldn’t open this paired Sessions view."
                case .layout: message = "Couldn’t apply this layout."
                case .fuel: message = "Fuel view unavailable."
                }
            }
            if currentPick == selected.id { currentPick = nil }
        }
    }

    private func cancelImport() {
        currentPick = nil
        pick = nil
        importTask?.cancel()
        importTask = nil
    }

    private func returnToTable() {
        fuelReader = nil
        fuelEdition = nil
        message = nil
    }

    private func clear() {
        returnToTable()
        scope = UUID()
        cancelImport()
        layout = .shipped
        locator = nil
        message = nil
    }

    private enum ReaderError: Error { case unavailable }

    nonisolated private static func read(_ file: URL) throws -> Data {
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        guard file.isFileURL else { throw ReaderError.unavailable }
        let fd = file.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) } ?? -1
        }
        guard fd >= 0 else { throw ReaderError.unavailable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 0, info.st_size <= 4096,
              let input = try handle.read(upToCount: 4097), let data = admitted(input) else { throw ReaderError.unavailable }
        return data
    }

    /// A credential-bearing local profile or unrecognized field must never enter the locator store.
    nonisolated static func admitted(_ data: Data) -> Data? {
        guard data.count <= 4096, PortableViewJSON.accepts(data),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(obj.keys) == ["version", "issuer", "audience", "host_id", "grant_id"],
              let version = obj["version"] as? NSNumber, CFGetTypeID(version) != CFBooleanGetTypeID(), version == 1,
              obj["issuer"] as? String == "https://vapor.town",
              obj["audience"] as? String == "vapor.sessions.paired.v1",
              let host = obj["host_id"] as? String, !host.isEmpty, host.utf8.count <= 256,
              !host.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let grant = obj["grant_id"] as? String, grant.hasPrefix("g-"), grant.utf8.count == 34,
              grant.utf8.dropFirst(2).allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { return nil }
        return try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
    }
}
