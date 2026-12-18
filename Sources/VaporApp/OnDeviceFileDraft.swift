// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation
import VaporAgents

/// Keep the instructions for a new file separate from an unsent chat draft.
/// Opening this form grants no access to other files or conversation history.
@MainActor
@Observable
final class OnDeviceFileDraft {
    var path = ""
    var instruction = ""
    var ready: Bool {
        !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

extension OnDeviceChat {
    var canStartFile: Bool {
        guard let folder else { return false }
        return activity == .idle && !confirmsClear && isReady && folder.suggestEdits &&
            folder.proposal == nil && folder.removal == nil && !folder.composing
    }

    func startFile() {
        guard canStartFile, let folder else { return }
        feedback = nil
        folder.composing = true
    }

    func leaveFile() {
        guard let folder, activity == .idle else { return }
        folder.composing = false
        folder.removal = nil
        feedback = nil
        focusEditor()
    }

    func proposeFile() {
        guard let folder, folder.composing, folder.suggestEdits, folder.newFile.ready,
              isReady, activity == .idle, folder.proposal == nil, folder.removal == nil, !confirmsClear else { return }
        let path = folder.newFile.path
        let instruction = folder.newFile.instruction
        folder.following = nil
        run(.answering) { chat in
            let proposal: LocalCodingProposal
            do {
                proposal = try await folder.workspace.proposeNewFile(
                    at: path, instruction: instruction, client: await chat.host.client()
                )
                try Task.checkCancellation()
                guard proposal.kind == .created else { throw LocalCodingError.invalidCreation }
            } catch {
                await folder.workspace.discard()
                throw error
            }
            folder.newFile = OnDeviceFileDraft()
            folder.composing = false
            folder.proposals = [proposal]
            folder.showsReview = true
            chat.recordProposal(for: proposal.path, instruction: instruction)
        }
    }

    /// A single Undo press never removes a file. The second control names
    /// the action and checks the same entry visible when confirmation opened.
    func removeCreatedFile(_ id: String) {
        guard let folder, let entry = folder.removal, entry.id == id, entry.kind == .created,
              folder.undoEntry == entry, folder.proposal == nil, !confirmsClear else { return }
        run(.editing) { chat in
            defer { folder.removal = nil; chat.focusEditor() }
            folder.following = nil
            do { try await folder.workspace.undoCreatedFile(id) }
            catch LocalCodingError.staleFile {
                await folder.workspace.discardUndo()
                folder.undoEntry = await folder.workspace.undoEntries.last
                chat.feedback = "Vapor couldn’t remove the file because it changed. Check the file in its folder."
                return
            }
            folder.undoEntry = await folder.workspace.undoEntries.last
            chat.record(.removed(entry.path))
        }
    }
}
