// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// One signed-in visit owns this bounded, in-memory list. Replacing it
/// disconnects any outstanding tab editor from the next visit.
@MainActor
public final class PhonePanels {
    fileprivate struct Key: Hashable, Sendable {
        let subject: FieldSubject
        let session: PairedQuestionSession?
    }

    public struct Visit: Equatable, Sendable {
        fileprivate let history: PhonePanels
        fileprivate let key: Key
        package var subject: FieldSubject { key.subject }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.history === rhs.history && lhs.key == rhs.key
        }

        @MainActor package var layout: ConversationPanel? {
            history.pages[key]
        }

        @MainActor package func save(_ panel: ConversationPanel, selected: ConversationPanel.Tab?) {
            guard let pins = panel.phonePins(for: subject, selected: selected) else { return }
            history.order.removeAll { $0 == key }
            if history.order.count >= 64 {
                history.pages.removeValue(forKey: history.order.removeFirst())
            }
            history.order.append(key)
            history.pages[key] = pins
        }
    }

    private var pages: [Key: ConversationPanel] = [:]
    private var order: [Key] = []
    public init() {}

    public func visit(_ row: TaskRecord) -> Visit? {
        guard let host = row.hostId, !host.isEmpty, !row.id.isEmpty else { return nil }
        let subject = FieldSubject(kind: .session, id: row.id, host: host, project: row.project)
        return Visit(history: self, key: Key(subject: subject, session: PairedQuestionSession(row)))
    }

    package func mission(_ subject: FieldSubject) -> Visit? {
        guard subject.kind == .mission, let host = subject.host, !host.isEmpty, !subject.id.isEmpty else { return nil }
        return Visit(history: self, key: Key(subject: subject, session: nil))
    }
}
