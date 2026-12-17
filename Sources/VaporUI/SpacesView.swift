// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

struct SpacesView: View {
    @State var model: SpacesModel
    let apps: NativeAppsModel
    let close: () -> Void
    @State private var copied: String?
    @Environment(\.scenePhase) private var scenePhase

    init(model: SpacesModel, apps: NativeAppsModel, close: @escaping () -> Void) {
        _model = State(initialValue: model)
        self.apps = apps
        self.close = close
    }

    var body: some View {
        GeometryReader { size in
            let margin: VaporPageMargin = size.size.width < 420 ? .compact : .regular
            if model.suspended {
                accessCheck.vaporPageMargin(margin)
            } else {
                workspace(margin, width: size.size.width)
            }
        }
        .background(VaporTheme.panelBg)
        .foregroundStyle(VaporTheme.ink)
        .font(VaporFont.regular(14))
        .privacySensitive()
        .task {
            if model.index == nil { await model.open() }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { break }
                if scenePhase == .active, model.index != nil { await model.refresh() }
            }
        }
        .onChange(of: scenePhase) {
            if scenePhase == .background { model.suspend() }
        }
        .onChange(of: scenePhase == .active && model.shouldCheckAccess) { _, check in
            if check { Task { await model.resume() } }
        }
        .onChange(of: model.scroll) { copied = nil }
        .onDisappear { model.close() }
    }

    private var accessCheck: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let notice = model.accessNotice {
                heading("Spaces")
                explanation(notice)
                if model.uncertain != nil {
                    explanation("Your change may have gone through. Leaving discards the retry. Check the space before sending again.")
                }
                action("Check access again", .inverted) { Task { await model.resume() } }
                    .accessibilityIdentifier("vapor.spaces.checkAccess")
                action(model.uncertain == nil ? "Close Spaces" : "Leave without retrying") {
                    model.close()
                    close()
                }
                .accessibilityIdentifier("vapor.spaces.discard")
            } else {
                caption("Checking access…")
            }
        }
        .frame(maxWidth: 620, maxHeight: .infinity, alignment: .leading)
        .frame(maxWidth: .infinity)
    }

    private func workspace(_ margin: VaporPageMargin, width: CGFloat) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button(action: back) {
                    VaporGlyphIcon(glyph: .chevronLeft, size: 14)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Back")
                .accessibilityIdentifier("vapor.spaces.back")
                .disabled(model.uncertain != nil)
                .help(model.uncertain == nil ? "Back" : "Retry the same request or leave without retrying.")
                Text(verbatim: title).font(VaporFont.bold(16)).lineLimit(2)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if model.busy {
                    caption("Working…")
                } else if model.canRefresh, model.message != nil, model.uncertain == nil {
                    Button("Retry") { Task { await model.refresh() } }
                        .buttonStyle(VaporActionButtonStyle(compact: true))
                }
            }
            .frame(minHeight: 50).vaporPageMargin(margin)
            VaporHairline(subtle: true)
            let list = model.page == .list && model.review == nil && model.installation == nil ? model.itemPosition : nil
            VaporSmoothScrollView(scrollToTopTrigger: list == nil ? model.scroll : 0, controller: list?.controller,
                                  initialOffsetY: list?.controller.verticalOffset ?? 0) {
                VStack(alignment: .leading, spacing: 16) {
                    if let message = model.message {
                        Text(verbatim: message).font(VaporFont.reading(13)).foregroundStyle(VaporTheme.err)
                            .accessibilityIdentifier("vapor.spaces.message")
                    }
                    content
                }
                .frame(maxWidth: 620, alignment: .leading)
                .frame(maxWidth: .infinity)
                .vaporPageMargin(margin)
                .padding(.vertical, 18)
                .vaporListDocument(list)
            }
            .id(list.map(ObjectIdentifier.init))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .disabled(model.busy)
        #if os(iOS)
        .vaporBackSwipe(width: width, perform: back)
        .accessibilityAction(.escape, back)
        #endif
    }

    private var title: String {
        if model.review != nil || model.installation != nil { return "Review" }
        switch model.page {
        case .home: return "Spaces"
        case .create: return "New space"
        case .join: return "Invitation"
        case .address: return "Open item"
        case .list: return model.detail?.name ?? "Space"
        case .people: return "People"
        case .design: return "View"
        case .item: return "Item"
        case .compose: return "Add item"
        case .edit: return "Edit item"
        case .copy: return "Copy from Apps"
        }
    }

    private func back() {
        guard !model.busy, !model.suspended else { return }
        if model.uncertain != nil {
            return
        } else if model.review != nil || model.installation != nil {
            model.dismissReview()
        } else {
            switch model.page {
            case .home: close()
            case .list: Task { await model.open() }
            case .create, .join, .address: model.show(.home)
            case .copy(nil): model.show(.compose)
            case .copy: model.show(.copy(nil))
            case .edit(let id): model.show(.item(id))
            default: model.show(.list)
            }
        }
    }

    @ViewBuilder private var content: some View {
        if let review = model.review {
            confirmation(review)
        } else if let installation = model.installation {
            designDetails(installation.review)
            explanation("Only this device will use the design. Your personal items stay private.")
            action(installation.review.kind == .update ? "Update app" : "Install app", .inverted) {
                Task { await model.install(apps: apps) }
            }
        } else if let detail = model.detail {
            switch model.page {
            case .list: list(detail)
            case .item(let id):
                if let item = detail.items.first(where: { $0.id == id }) { reader(item, in: detail) }
            case .compose: editor(nil)
            case .edit(let id):
                if let item = detail.items.first(where: { $0.id == id }) { editor(item) }
            case .copy(let id): copyFromApps(id)
            case .people: people(detail)
            case .design: designs(detail)
            default: EmptyView()
            }
        } else if let index = model.index {
            home(index)
        }
    }

    @ViewBuilder private func home(_ index: SpacesIndex) -> some View {
        switch model.page {
        case .create:
            explanation("Start with an empty list on vapor.town. People you invite can join and post items.")
            if let design = apps.snapshot?.app(model.setup) {
                explanation("Keep the \(design.view.name) view for yourself. Members and items stay in the other space.")
            }
            field("Space name", $model.name, "Up to 64 characters")
            field("Your name in this space", $model.label, "Up to 32 characters")
            action("Review", .inverted) { model.prepare(.create(trimmed(model.name), trimmed(model.label))) }
                .disabled(!valid(model.name, 64) || !valid(model.label, 32))
        case .join(let id):
            if let invite = index.invites.first(where: { $0.id == id }) {
                heading(invite.name)
                explanation("Members will see your name and the items you post. Only accept invitations you recognize.")
                field("Your name in this space", $model.label, "Up to 32 characters")
                action("Review", .inverted) { model.prepare(.accept(invite, trimmed(model.label))) }
                    .disabled(!valid(model.label, 32))
                action("Decline") { model.prepare(.decline(invite)) }
            }
        case .address:
            field("Item address", $model.address, "vapor://spaces/…", role: .code)
            explanation("Only members can open an item. An address cannot join a space for you.")
            action("Open", .inverted) {
                guard let address = SpaceAddress(trimmed(model.address)) else { return }
                Task { await model.open(space: address.space, item: address.item) }
            }
            .disabled(SpaceAddress(trimmed(model.address)) == nil)
        default:
            HStack(spacing: 10) {
                action("New space", .inverted) { model.show(.create) }
                action("Open item") { model.show(.address) }
            }
            if !index.invites.isEmpty {
                heading("Invitations")
                ForEach(index.invites) { invite in
                    row(invite.name, expires(invite)) { model.show(.join(invite.id)) }
                }
            }
            if index.spaces.isEmpty {
                explanation("Create a space or give a friend your invite code. Personal apps and items stay on this device.")
            }
            ForEach(index.spaces) { space in
                row(space.name, space.archived ? "Archived" : "") { Task { await model.open(space: space.id) } }
            }
            VaporHairline(subtle: true)
            heading("Your invite code")
            explanation("People with this code can invite you to a space. You choose whether to join.")
            copyable(index.code, label: "Copy code")
        }
    }

    @ViewBuilder private func people(_ space: SpaceDetail) -> some View {
        heading(space.name)
        if space.owner && !space.archived {
            field("Invite someone", $model.recipient, "Paste their invite code", role: .code)
            action("Review invitation", .inverted) { model.prepare(.invite(trimmed(model.recipient))) }
                .disabled(!SpaceAddress.isCode(trimmed(model.recipient)) || trimmed(model.recipient) == model.index?.code)
            ForEach(space.invites) { invite in
                caption("\(invite.code ?? "") · \(expires(invite))")
                action("Revoke invitation") { model.prepare(.revoke(invite)) }
            }
        }
        if let target = space.transferTo, !space.archived {
            if let person = space.members.first(where: { $0.id == target }) {
                caption("Ownership offered to \(person.label)")
            }
            if target == space.me { action("Accept ownership") { model.prepare(.acceptTransfer) } }
            if target == space.me || space.owner {
                action("Cancel transfer") { model.prepare(.cancelTransfer) }
            }
        }
        ForEach(space.members) { person in
            VaporHairline(subtle: true)
            heading(member(person, in: space))
            if space.owner && !space.archived && person.id != space.me {
                HStack(spacing: 8) {
                    if space.transferTo == nil {
                        action("Offer ownership") { model.prepare(.transfer(person)) }
                    }
                    action("Remove", .destructive) { model.prepare(.remove(person)) }
                }
            }
        }
        VaporHairline(subtle: true)
        if space.owner && !space.archived {
            explanation("To leave, transfer ownership or archive the space.")
            action("Archive space", .destructive) { model.prepare(.archive) }
        } else {
            action("Leave space", .destructive) { model.prepare(.leave) }
        }
        if !space.archived {
            action("Copy setup") {
                model.copySetup()
            }
        }
    }

    func member(_ person: SpaceMember, in space: SpaceDetail) -> String {
        let duplicate = space.members.filter { $0.label == person.label }.count > 1
        return person.label + (duplicate ? " · \(person.id.prefix(8))" : "") +
            (person.id == space.me ? " (you)" : "") + (person.role == "owner" ? " · Owner" : "")
    }

    private func expires(_ invite: SpaceInvite) -> String {
        let day = Date(timeIntervalSince1970: Double(invite.expiresAtMs) / 1000)
        return "Expires \(day.formatted(date: .abbreviated, time: .shortened))"
    }

    func trimmed(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }

    func valid(_ text: String, _ maximum: Int) -> Bool {
        !trimmed(text).isEmpty && trimmed(text).utf16.count <= maximum
    }

    func explanation(_ value: String) -> some View {
        Text(verbatim: value).font(VaporFont.reading(13)).foregroundStyle(VaporTheme.inkMuted)
            .fixedSize(horizontal: false, vertical: true)
    }

    func caption(_ value: String) -> some View {
        Text(verbatim: value).font(VaporFont.regular(13)).foregroundStyle(VaporTheme.inkMuted)
            .fixedSize(horizontal: false, vertical: true)
    }

    func heading(_ value: String) -> some View {
        Text(verbatim: value).font(VaporFont.bold(15)).fixedSize(horizontal: false, vertical: true)
    }

    func action(_ label: String, _ variant: VaporButtonVariant = .secondary, _ run: @escaping () -> Void) -> some View {
        Button(action: run) { Text(verbatim: label) }
            .buttonStyle(VaporActionButtonStyle(variant: variant))
    }

    func row(_ title: String, _ subtitle: String, _ run: @escaping () -> Void) -> some View {
        row(subtitle: subtitle, run: run) { heading(title) }
    }

    func row<Title: View>(subtitle: String, run: @escaping () -> Void, @ViewBuilder title: () -> Title) -> some View {
        Button(action: run) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    title()
                    if !subtitle.isEmpty { caption(subtitle) }
                }
                Spacer(minLength: 0)
                VaporGlyphIcon(glyph: .chevronRight, size: 12)
            }.padding(.vertical, 6).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .multilineTextAlignment(.leading)
    }

    func field(_ label: String, _ value: Binding<String>, _ example: String,
               lines: Int = 1, role: VaporTextRole = .ui) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            caption(label)
            TextField(example, text: value, axis: lines == 1 ? .horizontal : .vertical)
                .font(role.font(14))
                .lineLimit(1...lines)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .padding(11)
                .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityLabel(Text(verbatim: label))
        }
    }

    @ViewBuilder func copyable(_ value: String, label: String) -> some View {
        Text(verbatim: value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        action(copied == value ? "Copied" : label) {
            #if os(iOS)
            UIPasteboard.general.string = value
            #else
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value, forType: .string)
            #endif
            copied = value
        }
    }
}
