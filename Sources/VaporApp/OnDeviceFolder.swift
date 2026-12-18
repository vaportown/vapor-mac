// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Observation
import VaporAgents

/// The person grants access to one folder for one chat. Neither a session’s
/// working directory nor a path returned by the model can open another folder.
@MainActor
@Observable
final class OnDeviceFolder {
    let workspace: LocalCodingWorkspace
    var suggestEdits = false
    var proposals: [LocalCodingProposal] = []
    var showsReview = false
    var undoEntry: LocalCodingAction?
    var undoPath: String? { undoEntry?.path }
    // Only the next message can refer back to a successful Apply or Undo.
    // The workspace authenticates the receipt and reads the current file again.
    var following: LocalCodingAction?
    var newFile = OnDeviceFileDraft()
    var composing = false
    var removal: LocalCodingAction?
    var proposal: LocalCodingProposal? { proposals.first }
    var location: URL { workspace.root }
    var mode: LocalCodingMode { suggestEdits ? .propose : .readOnly }

    init(_ workspace: LocalCodingWorkspace) { self.workspace = workspace }

    func next() {
        guard proposals.count > 1 else { return }
        proposals.append(proposals.removeFirst())
    }

    func reviewed(_ id: String) {
        proposals.removeAll { $0.id == id }
        // Require a fresh Review action after each file. A second click or key
        // repeat on Apply must never land on another file's approval button.
        showsReview = false
    }

    static func pick(_ completion: @escaping @MainActor (URL?) -> Void) -> NSOpenPanel? {
        let picker = NSOpenPanel()
        picker.level = .modalPanel
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.canCreateDirectories = false
        picker.allowsMultipleSelection = false
        picker.resolvesAliases = false
        picker.prompt = "Use folder"
        picker.message = "Offline chat can list files and search or read source text in this folder. " +
            "Vapor can’t run commands. You review each edit before it can change a file."
        picker.begin { response in completion(response == .OK ? picker.url : nil) }
        return picker
    }
}

extension OnDeviceChat {
    enum FileDecision: Sendable, Equatable {
        case saved(String)
        case created(String)
        case removed(String)
        case discarded(String)
        case undone(String)

        var text: String {
            switch self {
            case .saved(let path): "Saved \(path)"
            case .created(let path): "Created \(path)"
            case .removed(let path): "Removed \(path)"
            case .discarded(let path): "Discarded the suggestion for \(path)"
            case .undone(let path): "Undid the edit to \(path)"
            }
        }

        var symbol: String {
            switch self {
            case .saved, .created: "checkmark.circle"
            case .removed: "trash"
            case .discarded: "xmark.circle"
            case .undone: "arrow.uturn.backward"
            }
        }
    }

    var canChooseFolder: Bool {
        isReady && activity == .idle && chooser == nil && folder == nil && turns.isEmpty && !confirmsClear
    }

    func chooseFolder() {
        guard canChooseFolder else { return }
        chooser = selectFolder { [weak self] url in
            guard let self else { return }
            chooser = nil
            if let url { attach(url) }
            focusEditor()
        }
    }

    func attach(_ url: URL) {
        guard canChooseFolder else { return }
        run(.opening) { chat in
            let workspace = try await chat.host.openFolder(url)
            try Task.checkCancellation()
            chat.folder = OnDeviceFolder(workspace)
            chat.focusEditor()
        }
    }

    func apply(_ id: String) {
        guard let folder, let proposal = folder.proposal, proposal.id == id, folder.showsReview,
              !confirmsClear else { return }
        run(.editing) { chat in
            folder.following = nil
            defer {
                folder.reviewed(id)
                chat.focusEditor()
            }
            try await folder.workspace.apply(id)
            folder.following = await folder.workspace.lastAction
            folder.undoEntry = await folder.workspace.undoEntries.last
            chat.record(proposal.kind == .created ? .created(proposal.path) : .saved(proposal.path))
            if folder.proposals.count > 1 { chat.feedback = "Saved one file. Review the next change when you’re ready." }
        }
    }

    func discard(_ id: String) {
        guard let folder, let proposal = folder.proposal, proposal.id == id, !confirmsClear else { return }
        run(.editing) { chat in
            await folder.workspace.discard(id)
            // A sibling proposal can be declined after saving another file.
            // Keep that save available for the first question after review.
            folder.following = await folder.workspace.lastAction
            chat.record(.discarded(proposal.path))
            folder.reviewed(id)
            chat.focusEditor()
        }
    }

    func undo() {
        guard let folder, let entry = folder.undoEntry, folder.proposal == nil, !confirmsClear,
              !folder.composing, activity == .idle else { return }
        if entry.kind == .created {
            folder.removal = entry
            feedback = nil
            return
        }
        run(.editing) { chat in
            folder.following = nil
            do { try await folder.workspace.undo() }
            catch LocalCodingError.staleFile {
                await folder.workspace.discardUndo()
                folder.undoEntry = await folder.workspace.undoEntries.last
                throw LocalCodingError.staleFile
            }
            folder.undoEntry = await folder.workspace.undoEntries.last
            folder.following = await folder.workspace.lastAction
            chat.record(.undone(entry.path))
            chat.focusEditor()
        }
    }
}

private extension OnDeviceHost {
    func openFolder(_ url: URL) throws -> LocalCodingWorkspace {
        try LocalCodingWorkspace(root: url)
    }
}
