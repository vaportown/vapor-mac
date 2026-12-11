// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import SwiftUI
import VaporMacCore

public struct SavedFuelAccess: Sendable {
    public let host: String
    public let field: ScopedFuelField
    public init(host: String, field: ScopedFuelField) { self.host = host; self.field = field }
}

public extension EnvironmentValues {
    @Entry var vaporSavedFuelAccess: SavedFuelAccess?
}

@MainActor
struct SavedFuelPoints: View {
    let access: SavedFuelAccess
    let project: String
    @State private var query = ""
    @State private var before: Int64?
    @State private var refresh = UUID()
    @State private var page: ScopedFuelField.Page?
    @State private var unavailable = false
    @State private var forget: ScopedFuelField.Saved?
    @State private var removing = false
    @State private var removalUnconfirmed = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Saved Fuel points").font(VaporFont.bold(18))
                Spacer()
                Button("Done") { dismiss() }
            }
            Text(project).foregroundStyle(VaporTheme.secondaryInk)
            TextField("Find a saved point or comment", text: $query)
                .onChange(of: query) { _, _ in before = nil; reload() }
            if removalUnconfirmed { Text("Could not confirm removal. Check the current list.") }
            if let page {
                if page.items.isEmpty { Text("No matching Fuel points.") }
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(page.items) { point in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(point.interval + " UTC").font(VaporFont.bold(13))
                                Text(point.quantity)
                                if !point.comment.isEmpty { Text(point.comment).textSelection(.enabled) }
                                Text(point.source.mark_id + " / " + point.source.revision)
                                    .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.secondaryInk)
                                Button("Forget point…") { removalUnconfirmed = false; forget = point }
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    if before != nil { Button("First page") { before = nil; reload() } }
                    if let next = page.next_before { Button("More points") { before = next; reload() } }
                }
            } else { Text(unavailable ? "Saved Fuel points unavailable." : "Reading saved points…") }
        }
        .padding(16).frame(minWidth: 300, idealWidth: 480, minHeight: 210, idealHeight: 480)
        .background(VaporTheme.panelBg).foregroundStyle(VaporTheme.ink)
        .task(id: refresh) {
            guard query.utf8.count <= 256 else { unavailable = true; return }
            let token = refresh
            while !Task.isCancelled {
                do {
                    let result = try await access.field.search(host: access.host, project: project, query: query, before: before)
                    guard !Task.isCancelled, refresh == token else { return }
                    page = result
                    unavailable = false
                } catch {
                    guard !Task.isCancelled, refresh == token else { return }
                    page = nil
                    unavailable = true
                }
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
        .confirmationDialog("Forget this saved Fuel point?", isPresented: Binding(
            get: { forget != nil }, set: { if !$0 && !removing { forget = nil } })) {
                Button("Forget point", role: .destructive) {
                    guard let point = forget, !removing else { return }
                    removing = true
                    Task {
                        defer { removing = false; forget = nil; reload() }
                        do { _ = try await access.field.forget(host: access.host, request: point.id) }
                        catch { removalUnconfirmed = true }
                    }
                }
            } message: {
                if let point = forget { Text(project + " · " + point.interval + " UTC · " + point.quantity) }
            }
    }

    private func reload() { page = nil; forget = nil; unavailable = false; refresh = UUID() }
}
#endif
