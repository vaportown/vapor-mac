// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

extension SpacesView {
    // spec[impl shared-space.post.preview]
    @ViewBuilder func confirmation(_ command: SpaceCommand) -> some View {
        if let space = command.detail {
            caption("Space on vapor.town")
            heading(space.name)
            caption(space.id)
            if command.change.publishes {
                explanation("Visible to these members and anyone who joins later")
                ForEach(space.members) { person in
                    Text(verbatim: member(person, in: space))
                }
            }
            VaporHairline(subtle: true)
        }
        reviewContent(command)
        VaporHairline(subtle: true)
        action(model.uncertain == nil ? command.confirmLabel : "Retry same request",
               command.change.destructive ? .destructive : .inverted) {
            Task { await model.confirm(apps: apps) }
        }
        .accessibilityIdentifier("vapor.spaces.confirm")
        if model.uncertain != nil {
            explanation("If you leave, check the space before trying again.")
            action("Leave without retrying") { close() }
        }
    }

    @ViewBuilder private func reviewContent(_ command: SpaceCommand) -> some View {
        switch command.change {
        case .create(let name, let label):
            heading(name)
            explanation("Start an empty space on vapor.town as \(label). Only you can read it until someone joins.")
        case .accept(let invite, let label):
            heading(invite.name)
            caption(invite.spaceId)
            explanation("Join as \(label). Membership shares no devices, sessions, or fuel.")
        case .decline(let invite):
            heading(invite.name)
            explanation("Decline this invitation. You will need another invitation to join.")
        case .invite(let code):
            heading("Invite someone")
            Text(verbatim: code)
            explanation("If they join, they can read every item in this space and post their own. This invitation expires in seven days.")
        case .revoke(let invite):
            heading("Revoke invitation")
            caption(invite.code ?? "")
            explanation("The recipient will need a new invitation to join.")
        case .remove(let person):
            heading(person.label)
            caption(person.id)
            explanation("This member loses access. Their posts stay in this space.")
        case .transfer(let person):
            heading(person.label)
            caption(person.id)
            explanation("If they accept, they can manage people and archive this space. You become a member.")
        case .acceptTransfer:
            explanation("You will manage membership. Pending invitations will close.")
        case .cancelTransfer:
            explanation("Ownership will stay with the current owner.")
        case .archive:
            explanation("Archiving permanently stops posts and invitations. Members can read items until they leave.")
        case .leave:
            if command.deletesSpace {
                heading("You are the last member.")
                Text("Leaving permanently deletes this archived space, all its items, and every design offer.").font(VaporFont.reading(13))
                    .foregroundStyle(VaporTheme.err)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                explanation("You lose access. Your posts stay in this space.")
            }
        case .add(let fields):
            heading("Post this item")
            values(fields, reviewing: true)
        case .edit(let item, let fields):
            caption("Replace revision \(item.revision)")
            values(item.values, reviewing: true)
            VaporHairline(subtle: true)
            heading("New version")
            values(fields, reviewing: true)
        case .delete(let item):
            explanation("Remove this item by \(item.authorLabel) for every member")
            values(item.values, reviewing: true)
        case .offer(let info):
            explanation("Anyone with this design can reuse and share it. Your personal items stay on this device.")
            designDetails(info)
        }
    }

    @ViewBuilder func designDetails(_ info: NativeAppReview) -> some View {
        heading(info.definition.name)
        caption("Version \(info.definition.version)")
        ForEach(NativeAppDesign.Change.allCases, id: \.self) { key in
            VStack(alignment: .leading, spacing: 4) {
                caption(key.label)
                Text(verbatim: info.definition.value(key))
            }
        }
        if !info.conflicts.isEmpty {
            explanation("Keeping your edits to " + info.conflicts.map { $0.label.lowercased() }.joined(separator: ", ") + ".")
        }
        caption("Publisher")
        Text(verbatim: info.publisher).textSelection(.enabled)
        caption("Design digest")
        Text(verbatim: info.digest).textSelection(.enabled)
    }
}

extension SpaceCommand {
    var deletesSpace: Bool {
        guard case .leave = change, let detail else { return false }
        return detail.archived && detail.members.count == 1
    }

    var confirmLabel: String { deletesSpace ? "Leave and delete space" : change.button }
}

private extension SpaceChange {
    var publishes: Bool {
        switch self {
        case .add, .edit, .delete, .offer: true
        default: false
        }
    }

    var destructive: Bool {
        switch self {
        case .remove, .delete, .archive, .leave, .revoke, .decline: true
        default: false
        }
    }

    var button: String {
        switch self {
        case .create: "Create space"
        case .accept: "Join space"
        case .decline: "Decline invitation"
        case .invite: "Send invitation"
        case .revoke: "Revoke invitation"
        case .remove: "Remove member"
        case .transfer: "Offer ownership"
        case .acceptTransfer: "Accept ownership"
        case .cancelTransfer: "Cancel transfer"
        case .leave: "Leave space"
        case .archive: "Archive space"
        case .add: "Post item"
        case .edit: "Save changes"
        case .delete: "Delete item"
        case .offer: "Offer design"
        }
    }
}
