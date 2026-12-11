// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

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
    @State private var choosing = false
    @State private var message: String?
    @State private var importTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if let locator, phase == .active {
                    ScopedSessionsView(scopeID: scope, openFuel: { fuel in
                        try await Task.detached {
                            try ScopedFuelReaders.paired(sessions: locator, fuel: fuel) { KeychainTokenStore().load() }
                        }.value
                    }) { mount in
                        guard let bearer = KeychainTokenStore().load() else { throw ReaderError.unavailable }
                        return try ScopedSessionsReaders.paired(locatorJSON: locator, deviceBearer: bearer, mount: mount)
                    }
                } else if phase == .active {
                    VStack(spacing: 14) {
                        Text("Reviewed Sessions").font(IOSType.title).accessibilityAddTraits(.isHeader)
                        Text(message ?? "Choose the Sessions view file issued by your Mac for this device.")
                            .font(IOSType.body).foregroundStyle(VaporTheme.inkMuted).multilineTextAlignment(.center)
                        Button("Choose view file") { choosing = true }
                            .buttonStyle(VaporActionButtonStyle(variant: .secondary))
                    }
                    .padding(IOSMetric.gutter)
                } else {
                    Color.clear.accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            VaporHairline()
            VaporMenuTrigger(id: "reviewed-session-options", coordinator: menus, items: {
                var items = [VaporMenuItem(id: "choose", title: "Choose view file") { choosing = true }]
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
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.json], allowsMultipleSelection: false) { result in
            guard case let .success(files) = result, let file = files.first else { return }
            clear()
            Self.saved.delete()
            let selected = scope
            importTask = Task {
                do {
                    let data = try await Task.detached { try Self.read(file) }.value
                    guard scope == selected, !Task.isCancelled else { return }
                    try Self.saved.save(token: String(decoding: data, as: UTF8.self))
                    locator = data
                } catch {
                    guard scope == selected, !Task.isCancelled else { return }
                    message = "Couldn’t open this view. Choose a paired Sessions view file from your Mac."
                }
            }
        }
        .vaporAppearance()
        .tint(VaporTheme.accent)
        .onAppear {
            if let saved = Self.saved.load() { locator = Self.admitted(Data(saved.utf8)) }
        }
        .onDisappear { clear() }
        .onChange(of: phase) { _, current in
            if current != .active { scope = UUID() }
        }
    }

    private func clear() {
        scope = UUID()
        importTask?.cancel()
        importTask = nil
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
