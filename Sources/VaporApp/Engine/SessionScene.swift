// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

extension VaporScene {
    /// Presentation values only. The host keeps login, grant and transport
    /// objects out of the renderer and checks the original binding on action.
    struct Card: Equatable, Sendable, Identifiable {
        let id: String
        let epoch: UInt64
        var title: String
        var project: String = ""
        var status: String = ""
        var detail: String = ""
        var latestResult = ""
        var hasProgress = false
        var needsYou: Bool = false
        var visual: Ornament?
        var state = ""
        var provider = ""
        var model = ""
        var age = ""
        var host = ""
        var supplement = ""
        var slot: Int?
        var topic: Int?
    }

    struct Reader: Equatable, Sendable, Identifiable {
        struct CompletedTurn: Equatable, Sendable {
            let number: Int
            let generated: Bool
            let passage: Passage
        }

        struct Preview: Equatable, Sendable {
            let turn: Int
            let request: Passage?
            let response: Passage?
            var originalRequest: String?
        }

        let id: String
        let epoch: UInt64
        var title: String
        var status: String = ""
        var launchPrompt: String = ""
        var chapter: String = ""
        var latest: String = ""
        var latestLabel: String = ""
        var composer: Composer?
        var hasWindowHeader = false
        var outgoing: String = ""
        var speaker: String = ""
        var sourceLabel: String = ""
        var chapterText: Passage?
        var completed: CompletedTurn?
        var responseText: Passage?
        var responseIsSummary = false
        var chapterTitle: String?
        var titleText: Passage?
        var preview: Preview?
        var summaryGap: Int?
        var canCheckSummaries = false

        var firstSummary: Passage? {
            if let chapterText, !chapter.isEmpty, !chapter.utf8.elementsEqual(latest.utf8) { return chapterText }
            if let completed, completed.generated { return completed.passage }
            return responseIsSummary ? responseText : nil
        }

        func contains(_ passage: Passage) -> Bool {
            titleText === passage || chapterText === passage || completed?.passage === passage || responseText === passage ||
                preview?.request === passage || preview?.response === passage
        }

        func sameBytes(as other: Reader?) -> Bool {
            guard let other else { return false }
            return id.utf8.elementsEqual(other.id.utf8) && title.utf8.elementsEqual(other.title.utf8)
                && (chapterTitle ?? "").utf8.elementsEqual((other.chapterTitle ?? "").utf8)
                && status.utf8.elementsEqual(other.status.utf8) && chapter.utf8.elementsEqual(other.chapter.utf8)
                && launchPrompt.utf8.elementsEqual(other.launchPrompt.utf8) && latest.utf8.elementsEqual(other.latest.utf8)
                && outgoing.utf8.elementsEqual(other.outgoing.utf8)
                && speaker.utf8.elementsEqual(other.speaker.utf8)
                && summaryGap == other.summaryGap
                && sourceLabel.utf8.elementsEqual(other.sourceLabel.utf8)
                && latestLabel.utf8.elementsEqual(other.latestLabel.utf8)
                && (composer?.draft ?? "").utf8.elementsEqual((other.composer?.draft ?? "").utf8)
        }
    }

    struct Composer: Equatable, Sendable {
        let epoch: UInt64
        var draft: String
        var placeholder: String = "Reply to this session"
        var action: String = "Reply"
        var canSubmit: Bool
        var note: String = ""
        var edit: UInt64 = 0
        var byteLimit: Int?
        var queues = false
    }
}
