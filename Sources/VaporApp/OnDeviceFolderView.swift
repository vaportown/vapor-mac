// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporAgents
import VaporUI

struct OnDeviceFolderTools: View {
    let chat: OnDeviceChat
    @Bindable var folder: OnDeviceFolder
    let menus: VaporOverlayCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: "folder").accessibilityHidden(true)
                Text(verbatim: folder.location.lastPathComponent)
                    .lineLimit(1).truncationMode(.middle)
                    .accessibilityLabel("Folder \(folder.location.path)")
                    .vaporActionHint(folder.location.path, id: "vapor.local.locationHint", in: menus)
                Spacer(minLength: 4)
                Toggle(isOn: $folder.suggestEdits) {
                    Text("Suggest edits").onTapGesture { folder.suggestEdits.toggle() }
                }
                    .toggleStyle(VaporToggleStyle(expands: false))
                    .accessibilityRepresentation { Toggle("Suggest edits", isOn: $folder.suggestEdits) }
                    .disabled(folder.proposal != nil || !chat.isReady)
                    .accessibilityLabel("Suggest edits")
                    .accessibilityHint("Review every change before Vapor can save it.")
                    .accessibilityIdentifier("vapor.local.suggestions")
            }
            if let proposal = folder.proposal {
                HStack(spacing: 6) {
                    Text(verbatim: proposal.path).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Button(proposal.kind == .created ? "Review file" :
                            folder.proposals.count == 1 ? "Review edit" : "Review \(folder.proposals.count) edits") {
                        folder.showsReview = true
                        chat.feedback = nil
                    }
                        .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                        .accessibilityIdentifier("vapor.local.review")
                }
            } else if let entry = folder.undoEntry {
                HStack(spacing: 6) {
                    Text(verbatim: entry.kind == .created ? "Created \(entry.path)" : "Edited \(entry.path)")
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Button("Undo", action: chat.undo)
                        .buttonStyle(VaporActionButtonStyle(compact: true))
                        .accessibilityLabel(entry.kind == .created ? "Undo creation of \(entry.path)" : "Undo edit to \(entry.path)")
                        .accessibilityHint(entry.kind == .created ? "Review before removing this file." : "Restore the previous file.")
                        .accessibilityIdentifier("vapor.local.undo")
                }
            }
        }
        .disabled(chat.activity != .idle || chat.confirmsClear)
        .font(VaporFont.regular(11))
        .foregroundStyle(VaporTheme.ink)
    }
}

struct OnDeviceReview: View {
    let chat: OnDeviceChat
    let folder: OnDeviceFolder
    let proposal: LocalCodingProposal
    let compact: Bool
    let menus: VaporOverlayCoordinator

    private enum Version: String, CaseIterable { case changes = "Changes", before = "Before", after = "After" }
    @State private var version = Version.changes
    @State private var showsLocation = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                ForEach(versions, id: \.self) { choice in
                    Button(choice.rawValue) { version = choice }
                        .buttonStyle(VaporActionButtonStyle(variant: choice == version ? .inverted : .secondary, compact: true))
                        .accessibilityAddTraits(choice == version ? .isSelected : [])
                        .accessibilityIdentifier("vapor.local.version.\(choice.rawValue.lowercased())")
                }
            }
            .vaporPageMargin(compact ? .compact : .regular)
            .padding(.vertical, 8)
            VaporSmoothScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(verbatim: proposal.path).font(VaporFont.bold(13))
                        .fixedSize(horizontal: false, vertical: true)
                    Button {
                        showsLocation.toggle()
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            VaporGlyphIcon(glyph: .folder, size: 11).accessibilityHidden(true)
                            Text(verbatim: showsLocation ? folder.location.path : folder.location.lastPathComponent)
                                .fixedSize(horizontal: false, vertical: true)
                            VaporGlyphIcon(glyph: showsLocation ? .chevronDown : .chevronRight, size: 11)
                                .accessibilityHidden(true)
                        }
                        .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Folder \(folder.location.path)")
                    .accessibilityValue(showsLocation ? "Expanded" : "Collapsed")
                    .accessibilityIdentifier("vapor.local.reviewFolder")
                    .vaporActionHint(showsLocation ? "Hide full path" : "Show full path", id: "vapor.local.reviewPathHint", in: menus)
                    VaporHairline(subtle: true)
                    source
                        .font(VaporFont.code(12))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("vapor.local.source")
                    Text(verbatim: proposal.validation.joined(separator: " · "))
                        .font(VaporFont.reading(12)).foregroundStyle(VaporTheme.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("vapor.local.validation")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .vaporPageMargin(compact ? .compact : .regular)
                .padding(.vertical, 8)
            }
            .id(version)
            VaporHairline()
            HStack(spacing: 8) {
                if folder.proposals.count > 1 {
                    Button("Next file", action: folder.next)
                        .buttonStyle(VaporActionButtonStyle(compact: true))
                        .accessibilityIdentifier("vapor.local.next")
                } else {
                    Text(proposal.kind == .created ? "New file" : "Line \(proposal.firstChangedLine)")
                        .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
                        .accessibilityLabel(proposal.kind == .created ? "New file" : "First change on line \(proposal.firstChangedLine)")
                }
                Spacer(minLength: 0)
                Button("Discard") { chat.discard(proposal.id) }
                    .buttonStyle(VaporActionButtonStyle(compact: true))
                    .accessibilityIdentifier("vapor.local.discard")
                Button(proposal.kind == .created ? "Create file" : "Apply edit") { chat.apply(proposal.id) }
                    .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                    .accessibilityHint(proposal.kind == .created ? "Create \(proposal.path) only if the name is available."
                                       : "Save the proposed change to \(proposal.path). You can undo the last edit in this chat.")
                    .accessibilityIdentifier("vapor.local.apply")
            }
            .disabled(chat.activity != .idle || chat.confirmsClear)
            .vaporPageMargin(compact ? .compact : .regular)
            .padding(.vertical, 10)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.local.proposal")
    }

    private var versions: [Version] {
        proposal.kind == .created ? [.changes, .after] : Version.allCases
    }

    @ViewBuilder
    private var source: some View {
        switch version {
        case .changes: Text(Self.diff(proposal.diff))
        case .before: Text(verbatim: proposal.before)
        case .after: Text(verbatim: proposal.after)
        }
    }

    /// Keep line numbers and +/- markers in the selectable source, including
    /// when the system suppresses color. File contents never become Markdown.
    private static func diff(_ text: String) -> AttributedString {
        var result = AttributedString()
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var row = AttributedString(String(line) + "\n")
            if line.hasPrefix("+ ") { row.foregroundColor = VaporTheme.ok }
            if line.hasPrefix("- ") { row.foregroundColor = VaporTheme.err }
            result += row
        }
        return result
    }
}

struct OnDeviceActions: View {
    let actions: [String]

    var body: some View {
        if !actions.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(actions.indices, id: \.self) { index in
                    Text(verbatim: actions[index])
                        .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("vapor.local.actions")
        }
    }
}
