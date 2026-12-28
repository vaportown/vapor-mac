// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import Foundation
import Observation

/// The workspace follows one connection. A project can contain several threads
/// and questions with a draft in progress in each one.
/// spec[impl compose.send.observed-revision] spec[impl writing.body.exact]
@MainActor @Observable public final class ForumDrafts {
    public init() {}

    struct Destination: Hashable {
        enum Kind: Hashable {
            case reply
            // The same ID can recur after a refresh. Never carry an answer
            // or the choice to keep it to a different question.
            case answer(Data)
        }
        let kind: Kind
        private let project: Data
        private let id: Data

        init(_ kind: Kind, project: String, id: String) {
            self.kind = kind
            self.project = Data(project.utf8)
            self.id = Data(id.utf8)
        }
    }

    struct Body {
        var text = ""
        var keepDecision = false
    }

    struct Submission {
        let destination: Destination
        let body: Body
        fileprivate let sequence: UInt64
    }

    private var entries: [Destination: Body] = [:]
    package var hasEdits: Bool { !entries.isEmpty || sending != nil }
    private var sequence: UInt64 = 0
    private(set) var sending: Destination?
    private(set) var confirmedReply: Destination?
    private var editedWhileSending = false
    private(set) var unconfirmed: Set<Destination> = []

    subscript(destination: Destination) -> Body {
        get { entries[destination] ?? Body() }
        set {
            let previous = self[destination]
            guard previous.keepDecision != newValue.keepDecision ||
                    !previous.text.utf8.elementsEqual(newValue.text.utf8) else { return }
            if sending == destination { editedWhileSending = true }
            if confirmedReply == destination { confirmedReply = nil }
            entries[destination] = newValue.text.isEmpty && !newValue.keepDecision ? nil : newValue
        }
    }

    func canSubmit(_ destination: Destination) -> Bool {
        sending == nil && !self[destination].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func begin(_ destination: Destination) -> Submission? {
        guard canSubmit(destination) else { return nil }
        sequence &+= 1
        editedWhileSending = false
        sending = destination
        confirmedReply = nil
        unconfirmed.remove(destination)
        return Submission(destination: destination, body: self[destination], sequence: sequence)
    }

    /// A host may acknowledge the write after a change to the Mac list.
    /// Match the submitted bytes here. The host can redact its reply.
    // spec[impl compose.send.observed-revision] spec[impl ui.action.check-before-repeat]
    public func pendingReply(project: String, thread: String, text: String) -> (@MainActor () -> Bool)? {
        let destination = Destination(.reply, project: project, id: thread)
        guard sending == destination, !editedWhileSending,
              self[destination].text.utf8.elementsEqual(text.utf8) else { return nil }
        return { [sequence] in
            self.sequence == sequence && self.sending == destination && !self.editedWhileSending
        }
    }

    func finish(_ submission: Submission, confirmed: Bool) {
        let destination = submission.destination
        guard sending == destination, submission.sequence == sequence else { return }
        sending = nil
        if !confirmed {
            unconfirmed.insert(destination)
        } else if !editedWhileSending {
            if destination.kind == .reply { confirmedReply = destination }
            entries[destination] = nil
        }
    }
}
