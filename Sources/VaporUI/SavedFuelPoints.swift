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

/// Resolve the confirmation and removal against the latest page from the host.
/// A new page can drop the selected point while the person reviews it.
struct SavedFuelPointSelection {
    private(set) var page: ScopedFuelField.Page?
    private(set) var selectedID: String?

    var selected: ScopedFuelField.Saved? { page?.items.first { $0.id == selectedID } }

    mutating func replace(with page: ScopedFuelField.Page?) {
        self.page = page
        if selected == nil { selectedID = nil }
    }
    mutating func review(_ id: String?) {
        selectedID = page?.items.first { $0.id == id }?.id
    }
    mutating func takeRemoval() -> String? {
        let current = selected?.id
        selectedID = nil
        return current
    }
}

@MainActor
struct SavedFuelPoints: View {
    let access: SavedFuelAccess
    let project: String
    @State private var query = ""
    @State private var before: Int64?
    @State private var refresh = UUID()
    @State private var selection = SavedFuelPointSelection()
    @State private var unavailable = false
    @State private var removing = false
    @State private var removalUnconfirmed = false
    @Environment(\.scenePhase) private var scene
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Saved Fuel points").font(VaporFont.bold(18))
                Spacer()
                Button("Done") { dismiss() }
            }.vaporPageMargin()
            Text(project).foregroundStyle(VaporTheme.secondaryInk).vaporPageMargin()
            TextField("Find a saved point or comment", text: $query)
                .onChange(of: query) { _, _ in before = nil; reload() }
                .vaporPageMargin()
            if removalUnconfirmed { Text("Could not confirm removal. Check the current list.").vaporPageMargin() }
            if let page = selection.page {
                // spec[impl field.browse.per-host]
                // The host filters each batch separately. Later pages can contain matches.
                if page.items.isEmpty { Text("No matching Fuel points on this page.").vaporPageMargin() }
                VaporSmoothScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(page.items) { point in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(point.interval + " UTC").font(VaporFont.bold(13))
                                Text(point.quantity)
                                if !point.comment.isEmpty { Text(point.comment).textSelection(.enabled) }
                                Text(point.source.mark_id + " / " + point.source.revision)
                                    .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.secondaryInk)
                                Button("Forget point…") { removalUnconfirmed = false; selection.review(point.id) }
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).vaporPageMargin()
                }
                if let point = selection.selected {
                    Text("Forget this saved Fuel point?").font(VaporFont.bold(14)).vaporPageMargin()
                    Text(project + " · " + point.interval + " UTC · " + point.quantity).vaporPageMargin()
                    HStack {
                        Button("Cancel") { selection.review(nil) }
                        Button("Forget point", role: .destructive, action: removeReviewedPoint)
                            .buttonStyle(VaporActionButtonStyle(variant: .destructive, compact: true))
                            .disabled(removing).accessibilityIdentifier("saved-fuel-confirm-forget")
                    }.vaporPageMargin()
                }
                HStack {
                    if before != nil { Button("First page") { before = nil; reload() } }
                    if let next = page.next_before { Button("More points") { before = next; reload() } }
                }.vaporPageMargin()
            } else { Text(unavailable ? "Saved Fuel points unavailable." : "Reading saved points…").vaporPageMargin() }
        }
        .buttonStyle(VaporActionButtonStyle(compact: true))
        .padding(.vertical, VaporPageMargin.regular.rawValue)
        .frame(minWidth: 300, idealWidth: 480, minHeight: 210, idealHeight: 480)
        .background(VaporTheme.panelBg).foregroundStyle(VaporTheme.ink)
        .task(id: refresh) {
            guard scene != .background, query.utf8.count <= 256 else { selection.replace(with: nil); unavailable = true; return }
            let token = refresh
            while !Task.isCancelled {
                do {
                    let result = try await access.field.search(host: access.host, project: project, query: query, before: before)
                    guard !Task.isCancelled, refresh == token else { return }
                    selection.replace(with: result)
                    unavailable = false
                } catch {
                    guard !Task.isCancelled, refresh == token else { return }
                    selection.replace(with: nil)
                    unavailable = true
                }
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
        .onChange(of: scene) { _, phase in
            if phase == .background || phase == .active { reload() }
        }
        .onDisappear { reload() }
    }

    private func removeReviewedPoint() {
        guard !removing, let id = selection.takeRemoval() else { return }
        removing = true
        Task {
            defer { removing = false; reload() }
            do { _ = try await access.field.forget(host: access.host, request: id) }
            catch { removalUnconfirmed = true }
        }
    }

    private func reload() {
        selection.replace(with: nil)
        unavailable = false
        refresh = UUID()
    }
}
#endif
