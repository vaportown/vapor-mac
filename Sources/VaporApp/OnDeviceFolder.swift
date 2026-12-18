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
    var undoPath: String?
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
        guard let folder, folder.proposal?.id == id, folder.showsReview,
              !confirmsClear else { return }
        run(.editing) { chat in
            defer {
                folder.reviewed(id)
                chat.focusEditor()
            }
            try await folder.workspace.apply(id)
            folder.undoPath = await folder.workspace.undoPaths.last
            if folder.proposals.count > 1 { chat.feedback = "Saved one file. Review the next change when you’re ready." }
        }
    }

    func discard(_ id: String) {
        guard let folder, folder.proposal?.id == id, !confirmsClear else { return }
        run(.editing) { chat in
            await folder.workspace.discard(id)
            folder.reviewed(id)
            chat.focusEditor()
        }
    }

    func undo() {
        guard let folder, folder.undoPath != nil, folder.proposal == nil, !confirmsClear else { return }
        run(.editing) { chat in
            do { try await folder.workspace.undo() }
            catch LocalCodingError.staleFile {
                await folder.workspace.discardUndo()
                folder.undoPath = await folder.workspace.undoPaths.last
                throw LocalCodingError.staleFile
            }
            folder.undoPath = await folder.workspace.undoPaths.last
            chat.feedback = "Undid the last edit."
            chat.focusEditor()
        }
    }
}

private extension OnDeviceHost {
    func openFolder(_ url: URL) throws -> LocalCodingWorkspace {
        try LocalCodingWorkspace(root: url)
    }
}
