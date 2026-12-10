// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// Native typing registers its own undo. These entries cover edits that arrive through the model.
@MainActor
public final class PromptEditorUndo {
    public struct Snapshot {
        public let text: String
        public let selection: NSRange
        public init(_ text: String, selection: NSRange) { self.text = text; self.selection = selection }
        public func selection(afterApplying newText: String) -> NSRange {
            if newText.hasPrefix(text), NSMaxRange(selection) <= (text as NSString).length,
               selection != NSRange(location: (text as NSString).length, length: 0) { return selection }
            return NSRange(location: (newText as NSString).length, length: 0)
        }
    }

    private var lastDictation: UUID?
    public init() {}
    public func separateTyping() { lastDictation = nil }

    public func record(_ before: Snapshot, dictation: UUID?, manager: UndoManager?,
                       restore: @escaping @MainActor (Snapshot) -> Snapshot?) {
        guard let manager else { return }
        if let dictation, dictation == lastDictation { return }
        lastDictation = dictation
        let ownsGroup = manager.groupingLevel == 0
        if ownsGroup { manager.beginUndoGrouping() }
        register(before, name: dictation == nil ? "Prompt edit" : "Dictation", manager: manager, restore: restore)
        if ownsGroup { manager.endUndoGrouping() }
    }

    private func register(_ state: Snapshot, name: String, manager: UndoManager,
                          restore: @escaping @MainActor (Snapshot) -> Snapshot?) {
        manager.registerUndo(withTarget: self) { [weak manager] target in
            MainActor.assumeIsolated {
                guard let manager, let inverse = restore(state) else { return }
                target.separateTyping()
                target.register(inverse, name: name, manager: manager, restore: restore)
            }
        }
        manager.setActionName(name)
    }
}
