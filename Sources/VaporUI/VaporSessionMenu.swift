// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporMacCore

/// Resolves a plugin's declarative menu against the current selection.
@MainActor
public enum VaporSessionMenu {
    public static func items(node: VaporViewNode, defaults: [VaporMenuItem], hasPrompt: Bool = true,
                             onAction: @escaping @MainActor (String) -> Void) -> [VaporMenuItem] {
        var result: [VaporMenuItem] = []
        var seen = Set<String>()
        func append(_ item: VaporMenuItem) {
            if seen.insert(item.id).inserted { result.append(item) }
        }
        func visit(_ node: VaporViewNode) {
            switch node {
            case .defaultSlot: defaults.forEach(append)
            case let .actionButton(id, label, _, _) where id == "session.open" || id == "session.copy_prompt":
                guard (id != "session.copy_prompt" || hasPrompt),
                      !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                append(VaporMenuItem(id: id, title: label) { onAction(id) })
            case .stack(_, _, let children): children.forEach(visit)
            case .sectionList(let sections): sections.forEach { $0.rows.forEach(visit) }
            default: break
            }
        }
        visit(node)
        return result
    }
}
