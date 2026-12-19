// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

extension MissionRoutePreferences {
    static let families = SessionModelChoice.allCases.filter { $0.provider != nil }

    subscript(_ work: MissionWork) -> [String] {
        get {
            switch work {
            case .routine: routine
            case .complex: complex
            case .taste: taste
            }
        }
        set {
            switch work {
            case .routine: routine = newValue
            case .complex: complex = newValue
            case .taste: taste = newValue
            }
        }
    }

    var editable: Bool {
        version == 1 && MissionWork.allCases.allSatisfy { work in
            let order = self[work]
            return !order.isEmpty && Set(order).count == order.count &&
                order.allSatisfy { SessionModelChoice(rawValue: $0)?.provider != nil }
        }
    }
}

// spec[impl routing.config.visible] spec[impl routing.config.conditional-write+2]
@MainActor @Observable
final class RoutingReview {
    struct Snapshot: Decodable {
        struct Switch: Decodable {
            let from: ProviderKind
            let to: ProviderKind?
        }

        let host: String
        let preferences: MissionRoutePreferences
        let managed: Bool
        let allowCrossProvider: Bool
        let allowModelFallback: Bool
        let ready: [ProviderKind]
        let example: Switch?

        func valid(for hostID: String) -> Bool {
            guard SessionIdentity.same(host, hostID), preferences.editable,
                  ready.allSatisfy({ provider in
                      if case .unknown = provider { return false }
                      return true
                  }) else { return false }
            guard let example else { return ready.isEmpty }
            guard ready.contains(example.from) else { return false }
            guard let to = example.to else { return true }
            if to == example.from { return ready.filter { $0 == to }.count >= 2 }
            return allowCrossProvider && ready.contains(to)
        }

        var limitExample: String {
            guard let example else { return "Add a login with available capacity to preview a switch." }
            guard let next = example.to else {
                return "If \(example.from.displayName) reaches its limit, Vapor waits for capacity."
            }
            if example.from == next {
                return "At a limit, Vapor can switch to another \(next.displayName) login."
            }
            return "At a limit, Vapor can switch from \(example.from.displayName) to \(next.displayName)."
        }

        var eligible: String {
            var names = [String]()
            for provider in [ProviderKind.claude, .codex, .antigravity] {
                let count = ready.filter { $0 == provider }.count
                if count > 0 { names.append("\(count) \(provider.displayName)") }
            }
            return names.joined(separator: " · ")
        }
    }

    struct Edit: Encodable {
        let host: String
        let expected: MissionRoutePreferences
        let preferences: MissionRoutePreferences
    }

    typealias Run = ([String], Data) async throws -> Data
    private(set) var snapshot: Snapshot?
    private(set) var busy = false
    private(set) var message: String?
    private(set) var draft: MissionRoutePreferences?
    var work: MissionWork = .routine

    var order: [String] {
        get { draft?[work] ?? [] }
        set {
            guard !busy, var next = draft else { return }
            next[work] = newValue
            if next.editable { draft = next }
        }
    }

    func begin() {
        guard !busy, let snapshot, !snapshot.managed else { return }
        draft = snapshot.preferences
        message = nil
    }

    func cancel() {
        guard !busy else { return }
        draft = nil
        message = nil
    }

    private func read(host: String, run: Run) async throws -> Snapshot {
        let bytes = try await run(["routing", "review"], Data())
        try Task.checkCancellation()
        let result = try MissionWire.decode(Snapshot.self, from: bytes)
        guard result.valid(for: host) else { throw CocoaError(.fileReadCorruptFile) }
        return result
    }

    func load(host: String, run: Run) async {
        guard !busy, draft == nil else { return }
        busy = true
        defer { busy = false }
        snapshot = try? await read(host: host, run: run)
        message = nil
    }

    var canSave: Bool {
        guard !busy, let snapshot, !snapshot.managed, let draft, draft.editable else { return false }
        return draft != snapshot.preferences
    }

    func save(run: Run) async {
        guard canSave, let reviewed = snapshot, let draft else { return }
        busy = true
        defer { busy = false }
        let edit = Edit(host: reviewed.host, expected: reviewed.preferences, preferences: draft)
        do {
            // The host compares the original order under the same file lock
            // used by terminal saves. Re-read even after an uncertain reply.
            let input = try MissionWire.encode(edit)
            _ = try? await run(["routing", "set", "--if-unchanged-stdin"], input)
            try Task.checkCancellation()
            let confirmed = try await read(host: reviewed.host, run: run)
            snapshot = confirmed
            self.draft = nil
            message = confirmed.preferences == draft && !confirmed.managed
                ? "Saved for future launches."
                : "The order on this Mac differs from your edit. Review it before making another change."
        } catch {
            self.draft = nil
            snapshot = nil
            message = "Couldn’t confirm the save. Check the order on this Mac before trying again."
        }
    }
}

struct RoutingSettings: View {
    let store: PoolStore
    let menus: VaporOverlayCoordinator
    var onboarding = false

    var body: some View {
        if let connection = AutomaticSummarySettings.Connection.current(store, onboarding: onboarding),
           store.daemonFeatures?.features.contains(DaemonCapabilitySet.routingReview) == true {
            RoutingReviewForm(host: connection.name, menus: menus) { arguments, data in
                try await connection.run(arguments, input: data, on: store, onboarding: onboarding)
            }
            .id(connection)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text("Vapor checks available logins when a session hits a limit.")
                if store.daemonFeatures != nil,
                   AutomaticSummarySettings.Connection.current(store, onboarding: onboarding) != nil {
                    Text("Update the host on this Mac to edit the model order for Missions here. To see the order in Terminal, run vapor routing show.")
                        .textSelection(.enabled)
                } else {
                    Text("Connect to this Mac’s host to see which logins are ready and choose a model order for Missions.")
                }
            }
            .font(VaporFont.reading(12)).foregroundStyle(VaporTheme.inkMuted)
        }
    }
}

struct RoutingReviewForm: View {
    let host: String
    let menus: VaporOverlayCoordinator
    let run: RoutingReview.Run
    @State private var model = RoutingReview()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let status = model.snapshot {
                if !status.ready.isEmpty {
                    Text("Ready · \(status.eligible)").font(VaporFont.regular(13)).foregroundStyle(VaporTheme.ink)
                }
                Text(status.limitExample).accessibilityIdentifier("vapor.routing.example")
                Text("Example for a standard text session after any reset. An app, a pinned model, or a queued image can limit the choices.")
                Text(status.allowCrossProvider ? "Switching between providers allowed" : "Sessions stay with the same provider")
                Text(status.allowModelFallback ? "Model fallback allowed" : "Model fallback off")
                VaporHairline()
                Text("Mission models").font(VaporFont.bold(14)).foregroundStyle(VaporTheme.ink)
                Text("Vapor tries these families in order for new launches. This choice leaves summary permissions unchanged.")
                if model.draft != nil {
                    editor
                } else {
                    ForEach(MissionWork.allCases, id: \.self) { work in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(label(work)).font(VaporFont.regular(12)).foregroundStyle(VaporTheme.ink)
                            Text(status.preferences[work].map(\.capitalized).joined(separator: " → "))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if status.managed {
                        Text("This host uses scoped routing. Its settings control the order.")
                    } else {
                        Button("Change model order") { model.begin() }
                            .accessibilityIdentifier("vapor.routing.edit")
                    }
                }
            } else if model.busy {
                Text("Checking routing on this Mac…")
            } else if model.message == nil {
                Text("Couldn’t check this Mac’s routing settings.")
            }
            if let message = model.message { Text(message).foregroundStyle(VaporTheme.ink) }
            if model.draft == nil {
                Button("Refresh routing") { Task { await model.load(host: host, run: run) } }
            }
        }
        .font(VaporFont.reading(12))
        .foregroundStyle(VaporTheme.inkMuted)
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
        .disabled(model.busy)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .task { await model.load(host: host, run: run) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.load(host: host, run: run) }
        }
    }

    @ViewBuilder private var editor: some View {
        VaporMiniSegmented(selection: $model.work, options: MissionWork.allCases.map {
            .init(id: $0, label: $0 == .taste ? "Writing" : label($0), accessibilityId: "vapor.routing." + $0.rawValue)
        })
        Text(label(model.work)).font(VaporFont.regular(13)).foregroundStyle(VaporTheme.ink)
        ForEach(model.order, id: \.self) { id in
            if let index = model.order.firstIndex(of: id) {
                HStack(spacing: 6) {
                    Text("\(index + 1). \(id.capitalized)").foregroundStyle(VaporTheme.ink)
                    Spacer(minLength: 0)
                    move(id, by: -1, in: model.order)
                    move(id, by: 1, in: model.order)
                    Button("Remove") { model.order.removeAll { $0 == id } }
                        .disabled(model.order.count == 1)
                        .accessibilityLabel("Remove \(id.capitalized)")
                }
            }
        }
        ForEach(MissionRoutePreferences.families.filter { !model.order.contains($0.rawValue) }, id: \.self) { family in
            Button("Add \(family.label) · \(family.provider?.displayName ?? "")") {
                model.order.append(family.rawValue)
            }
        }
        HStack {
            Button("Save order") { Task { await model.save(run: run) } }
                .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                .disabled(!model.canSave)
                .accessibilityIdentifier("vapor.routing.save")
            Button("Cancel") { model.cancel() }
        }
    }

    private func move(_ id: String, by step: Int, in order: [String]) -> some View {
        let possible = order.firstIndex(of: id).map { order.indices.contains($0 + step) } == true
        return Button {
            guard let index = model.order.firstIndex(of: id), model.order.indices.contains(index + step) else { return }
            withAnimation(VaporMotion.animation(VaporMotion.micro, reduceMotion: reduceMotion)) {
                model.order.swapAt(index, index + step)
            }
        } label: {
            VaporGlyphIcon(glyph: .chevronDown, size: 12).rotationEffect(.degrees(step < 0 ? 180 : 0))
        }
        .disabled(!possible)
        .accessibilityLabel("Move \(id.capitalized) \(step < 0 ? "up" : "down")")
        .vaporActionHint("Move \(id.capitalized) \(step < 0 ? "up" : "down")",
                         id: "vapor.routing.hint.\(id).\(step)", in: menus)
        .accessibilityIdentifier("vapor.routing.move.\(id).\(step)")
    }

    private func label(_ work: MissionWork) -> String {
        work == .taste ? "Writing and design" : work.rawValue.capitalized
    }
}
