// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

@MainActor
struct SessionPhonePanel: View {
    typealias Service = SessionPhoneAccess
    let service: Service

    enum Screen {
        case closed, working, unavailable
        case manage(Service.Selection, [QuestionPhone]?)
        case read(Service.Preview)
        case choose(QuestionPhone, Service.Link, [Service.Action])
        case confirm(QuestionPhone, Service.Grant)
        case code(Service.Grant)
    }
    @State private var screen: Screen = .closed
    @State private var selected = Set<Service.Action>()
    @State private var operation: Task<Void, Never>?
    @State private var visit = UUID()
    @Environment(\.scenePhase) private var scene

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if case .closed = screen {
                Button("Manage iPhone access…") { reload() }
                    .help("Review sharing and replies for this session.")
                    .accessibilityIdentifier("vapor.session.phone")
            } else {
                HStack {
                    Text("iPhone access").font(VaporFont.bold(13))
                    Spacer()
                    Button("Close") { close() }
                        .keyboardShortcut(.cancelAction)
                }
                switch screen {
                case .manage, .code:
                    ViewThatFits(in: .vertical) {
                        content
                        VaporSmoothScrollView { content }
                    }
                    .frame(maxHeight: 286, alignment: .topLeading)
                default:
                    content
                }
            }
        }
        .font(VaporFont.reading(12))
        .buttonStyle(VaporActionButtonStyle(compact: true))
        .foregroundStyle(VaporTheme.ink)
        .privacySensitive()
        .onDisappear { reset() }
        .onChange(of: scene) { _, phase in if phase == .background { reset() } }
    }

    @ViewBuilder private var content: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch screen {
            case .closed: EmptyView()
            case .working: Text("Checking this session…")
            case .unavailable:
                Text("Couldn’t confirm access. Check this Mac’s connection and review sharing before trying again. Only sessions started on this host can be shared.")
                Button("Check sharing") { reload() }.accessibilityIdentifier("vapor.session.phone.check")
            case .manage(let access, let phones):
                manage(access, phones)
            case .read(let preview):
                Text("Share live status with \(preview.phone.name)?").font(VaporFont.bold(13))
                Text(verbatim: "\(preview.name) · \(preview.status)")
                Text("This name and status stay shared until you stop sharing. The phone can’t send messages yet.")
                HStack {
                    Button("Share status") {
                        start {
                            try await service.admit(preview)
                            return try await choices(preview.phone)
                        }
                    }.accessibilityIdentifier("vapor.session.phone.read")
                    Button("Cancel") { close() }
                }
            case .choose(let phone, let link, let actions):
                Text("Allow on \(phone.name)").font(VaporFont.bold(13))
                Text("Choose what the phone can send for up to five minutes. Approvals stay on this Mac.")
                ForEach(actions, id: \.self) { action in
                    Button((selected.contains(action) ? "✓  " : "○  ") + action.label) {
                        if !selected.insert(action).inserted { selected.remove(action) }
                    }
                    .accessibilityLabel(action.label)
                    .accessibilityValue(selected.contains(action) ? "Selected" : "Off")
                    .accessibilityIdentifier("vapor.session.phone." + action.rawValue)
                }
                HStack {
                    Button("Review access") {
                        let requested = actions.filter(selected.contains)
                        start { .confirm(phone, try await service.prepare(phone, link: link, actions: requested)) }
                    }.disabled(selected.isEmpty).accessibilityIdentifier("vapor.session.phone.review")
                    Button("Back") { reload() }
                }
            case .confirm(let phone, let grant):
                Text(verbatim: service.title).font(VaporFont.bold(13))
                Text(verbatim: label(phone.id, [phone])).help(phone.id)
                details(grant)
                Button("Allow until \(time(grant))") {
                    start { .code(try await service.approve(grant, phone: phone)) }
                }.accessibilityIdentifier("vapor.session.phone.confirm")
            case .code(let grant):
                if let json = try? grant.locator.json, let code = try? PairedInputLocator.code(for: json),
                   let image = questionCodeImage(code), grant.expires > Date() {
                    Text("Tap Scan session code below the shared summaries or under this Mac in Settings → Computers. Tap the code in the viewfinder.")
                    Image(decorative: image, scale: 1).interpolation(.none).resizable().scaledToFit()
                        .frame(width: 174, height: 174).padding(12).background(.white)
                        .accessibilityLabel("Session code for the reviewed iPhone")
                }
                revoke(grant)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func manage(_ access: Service.Selection, _ phones: [QuestionPhone]?) -> some View {
        if let grant = access.current {
            Text(grant.approved ? "Input allowed until \(time(grant))" : "Awaiting review")
            Text(verbatim: label(grant.locator.device_id, phones)).font(VaporFont.bold(13))
            details(grant)
            if grant.approved {
                Button("Show session code") {
                    start {
                        let live = try await service.selection(grant.locator.device_id)
                        guard let now = live.current, live.selected?.matches(now.locator) == true,
                              now == grant, now.expires > Date() else { throw Service.Problem.changed }
                        return .code(now)
                    }
                }
            }
            revoke(grant)
        }
        LazyVStack(alignment: .leading, spacing: 6) {
            ForEach(access.views, id: \.row_id) { link in
                Text(verbatim: "Live status · " + label(link.device_id, phones))
                Button("Stop sharing this session") {
                    reload { try await service.forget(link) }
                }
            }
        }
        if access.current == nil {
            if let phones {
                if phones.isEmpty { Text("Connect an iPhone using the same Vapor login, then check again.") }
                ForEach(phones) { phone in
                    let shared = access.views.contains { $0.device_id == phone.id }
                    Button((shared ? "Choose input" : "Review status") + " · " + label(phone.id, phones)) {
                        start {
                            if shared { return try await choices(phone) }
                            return .read(try await service.preview(phone))
                        }
                    }.accessibilityIdentifier("vapor.session.phone.device." + phone.id)
                }
                Button("Refresh") { reload() }
            } else {
                Text("Checking connected phones…")
            }
        }
    }

    private func label(_ id: String, _ phones: [QuestionPhone]?) -> String {
        guard let phone = phones?.first(where: { $0.id == id }) else { return id }
        return phone.name + " · " + (id.count <= 12 ? id : "…" + id.suffix(8))
    }

    private func details(_ grant: Service.Grant) -> some View {
        Text(verbatim: grant.actions.map(\.label).joined(separator: " · "))
    }

    private func time(_ grant: Service.Grant) -> String {
        grant.expires.formatted(date: .omitted, time: .standard)
    }

    private func revoke(_ grant: Service.Grant) -> some View {
        Button(grant.approved ? "Stop input" : "Discard review") {
            reload { try await service.revoke(grant) }
        }.accessibilityIdentifier("vapor.session.phone.revoke")
    }

    private func choices(_ phone: QuestionPhone) async throws -> Screen {
        let options = try await service.selection(phone.id)
        guard let link = options.selected, !options.actions.isEmpty, options.current == nil else {
            return .manage(options, (try? await service.phones()) ?? [])
        }
        return .choose(phone, link, options.actions)
    }

    private func start(_ work: @escaping @MainActor () async throws -> Screen) {
        operation?.cancel()
        let token = UUID()
        visit = token
        screen = .working
        operation = Task {
            let next: Screen
            do { next = try await work() } catch { next = .unavailable }
            guard visit == token, !Task.isCancelled else { return }
            guard service.current() else { reset(); return }
            screen = next
            let expires: Date?
            switch next {
            case .code(let grant):
                service.present(grant)
                expires = grant.expires
            case .confirm(_, let grant): expires = grant.expires
            case .manage(let access, nil):
                let phones = (try? await service.phones()) ?? []
                guard visit == token, !Task.isCancelled, service.current() else { return }
                screen = .manage(access, phones)
                expires = access.current?.expires
            default: expires = nil
            }
            guard let expires else { return }
            do { try await Task.sleep(for: .seconds(max(0, min(301, expires.timeIntervalSinceNow)))) }
            catch { return }
            if visit == token { reset() }
        }
    }

    private func reload(after update: (@MainActor () async throws -> Void)? = nil) {
        selected.removeAll()
        start {
            try await update?()
            return .manage(try await service.selection(), nil)
        }
    }

    private func close() {
        switch screen {
        case .read(let preview):
            start { try await service.discard(preview); return .closed }
        case .confirm(_, let grant):
            start { try await service.revoke(grant); return .closed }
        default: reset()
        }
    }

    private func reset() {
        visit = UUID()
        operation?.cancel()
        operation = nil
        selected.removeAll()
        screen = .closed
    }
}
