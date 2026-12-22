// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CoreGraphics
import Foundation

extension VaporScene {
    /// Match the main prompt's field, text gutter and action row. The same
    /// geometry drives hit testing, native input and the visible scene.
    enum ReplyLayout {
        static let minimumReaderHeight: CGFloat = 224
        static let leading: CGFloat = 29
        static let trailing: CGFloat = 11
        static let top: CGFloat = 10
        static let bar: CGFloat = 42
        static let padding: CGFloat = 2

        static func textBox(_ field: CGRect) -> CGRect {
            // Small independent editor fixtures and previews need no toolbar.
            guard field.height >= 72, field.width >= 128 else {
                return field.insetBy(dx: min(11, field.width / 4), dy: min(10, field.height / 4))
            }
            return CGRect(x: field.minX + leading, y: field.minY + top,
                          width: field.width - leading - trailing, height: field.height - top - bar)
        }

        static func sendBox(_ field: CGRect) -> CGRect {
            CGRect(x: field.maxX - 86, y: field.maxY - 35, width: 74, height: 27)
        }
    }

    /// Only the current reader has a text cache. A session or permission
    /// change destroys it immediately. Wheel ticks reuse the measured heights.
    struct Conversation {
        static let editorID = "composer.editor"
        static let pendingStatus = "pending.status"
        private struct Caption {
            let id: ID
            let index: Int
            let label: String
            let fragments: [CGRect]
        }

        private struct Line {
            let text: String
            let width: CGFloat
            let style: Style
            let passage: Passage?
            let height: CGFloat
            let captions: [Caption]
        }
        private var lines: [ID: Line] = [:]
        private var offset: CGFloat = 0
        private var limit: CGFloat = 0
        // Keep only the layout identity and position. A withdrawn paragraph
        // must never survive in a scroll bookmark.
        private var reading: (id: ID, revision: UInt64?, start: CGFloat)?

        // spec[impl session.timeline.chapter-reader]
        // A tall reply can hide the whole summary at the live end. Keep the
        // two destinations in the document so they cannot cover selected text.
        // Retain only geometry and the passage revision across frames.
        private var returnFrom: UInt64?
        private var requestedJump: (revision: UInt64, latest: Bool)?

        mutating func jump(toLatest: Bool, revision: UInt64) {
            returnFrom = toLatest ? nil : revision
            requestedJump = (revision, toLatest)
        }

        private mutating func navigate(_ data: Reader, body: CGRect, flow: inout [Node],
                                       end: inout CGFloat) -> CGFloat? {
            guard data.hasWindowHeader, body.height >= 100, let summary = data.firstSummary,
                  let paragraph = flow.firstIndex(where: { $0.passage === summary }),
                  end + 12 - flow[paragraph].rect.minY > body.height else {
                returnFrom = nil
                return nil
            }
            if returnFrom != summary.revision { returnFrom = nil }
            var start = paragraph
            // Bring the heading along when at least two lines of the summary
            // will still fit. A tall title stays reachable by scrolling up.
            let returnRow: CGFloat = 33
            let text = flow[paragraph].rect
            let room = body.height - 6 - returnRow - min(38, text.height)
            while start > 0, ["chapter.title", "turn.label", "speaker", "turn"].contains(flow[start - 1].id),
                  text.minY - flow[start - 1].rect.minY <= room {
                start -= 1
            }
            let width = min(104, body.width)
            let y = flow[start].rect.minY
            // Add the way back only for an explicit jump. Inserting it as a
            // reply becomes a completed turn would push the reader down.
            if returnFrom != nil {
                for i in start..<flow.count { flow[i].rect.origin.y += returnRow }
                let latest = CGRect(x: body.minX, y: y, width: width, height: 27)
                flow.insert(.init(id: "reader.toLatest", rect: latest, clip: body, style: .button,
                                  text: "Latest ↓", role: .button, label: "Go to latest", identifier: "vapor.reader.toLatest",
                                  target: .init(id: "reader.toLatest", epoch: data.epoch, intent: .action("toLatest"),
                                                edit: summary.revision, session: data.id)), at: start)
            }
            let last = flow[flow.count - 1].rect
            let beside = last.maxX + 8 + width <= body.maxX
            let earlier = CGRect(x: beside ? last.maxX + 8 : body.minX, y: beside ? last.minY : last.maxY + 6,
                                 width: width, height: 27)
            flow.append(.init(id: "reader.toSummary", rect: earlier, clip: body, style: .button,
                              text: "Summary ↑", role: .button, label: "Go to summary", identifier: "vapor.reader.toSummary",
                              target: .init(id: "reader.toSummary", epoch: data.epoch, intent: .action("toSummary"),
                                            edit: summary.revision, session: data.id)))
            end = max(last.maxY, earlier.maxY)
            return max(0, y - body.minY - 6)
        }

        mutating func scroll(_ delta: CGFloat) -> Bool {
            let next = min(limit, max(0, offset + delta))
            guard next != offset else { return false }
            if next >= limit { returnFrom = nil }
            offset = next
            return true
        }

        mutating func clearMeasurements() { lines.removeAll(keepingCapacity: true) }

        @MainActor private mutating func measured(_ id: ID, _ text: String, _ style: Style, _ width: CGFloat,
                                       passage: Passage? = nil, typeset: SetPassage? = nil,
                                       measure: Measure) -> CGFloat {
            if let known = lines[id], known.width == width, known.style == style,
               known.passage === passage, known.text.utf8.elementsEqual(text.utf8) {
                return known.height
            }
            let set = passage.flatMap { typeset?($0, style, width) }
            let value = set?.height ?? measure(text, style, width)
            let height = max(19, min(1_000_000, value.isFinite ? value.rounded(.up) : 19))
            var captions: [Caption] = []
            if let passage, let set {
                let source = passage.text as NSString
                for index in set.links.keys.sorted() where passage.runs.indices.contains(index) {
                    let run = passage.runs[index]
                    guard run.address != nil, let fragments = set.links[index] else { continue }
                    captions.append(Caption(id: "\(id).link.\(passage.revision).\(index)", index: index,
                                            label: source.substring(with: run.range), fragments: fragments))
                }
            }
            lines[id] = Line(text: text, width: width, style: style, passage: passage,
                             height: height, captions: captions)
            return height
        }

        @MainActor mutating func place(_ data: Reader, in area: CGRect, submitted: Bool,
                            typeset: SetPassage? = nil, measure: Measure, into nodes: inout [Node]) {
            let jump = requestedJump
            requestedJump = nil
            let x = area.minX
            let width = area.width
            let inset = min(18, width / 10)
            let available = width - 2 * inset
            let top = area.minY
            nodes.append(.init(id: "reader", rect: area, clip: area, style: .panel,
                               target: .init(id: "reader", epoch: data.epoch, intent: .action("read"), session: data.id)))
            guard width >= 128, area.height >= 56 else { return }
            let progress = data.hasWindowHeader && !data.status.isEmpty && area.height >= 230
            let header: CGFloat = data.hasWindowHeader ? (progress ? 32 : 8) : (area.height >= 180 ? 64 : 42)
            if progress {
                let rect = CGRect(x: x + inset, y: top + 12, width: available, height: 18)
                nodes.append(.init(id: "reader.status", rect: rect, clip: area, style: .muted, text: data.status,
                                   role: .text, label: data.status, identifier: "vapor.reader.status"))
            }
            if !data.hasWindowHeader {
                let title = CGRect(x: x + inset, y: top + 10, width: max(1, available - 42), height: 21)
                nodes.append(.init(id: "reader.title", rect: title, clip: area, style: .heading,
                                   text: data.title, role: .text, label: data.title, identifier: "vapor.reader.title"))
                if header > 42, !data.status.isEmpty {
                    let rect = CGRect(x: title.minX, y: title.maxY + 2, width: title.width, height: 17)
                    nodes.append(.init(id: "reader.status", rect: rect, clip: area, style: .muted, text: data.status,
                                       role: .text, label: data.status, identifier: "vapor.reader.status"))
                }
                let button = CGRect(x: area.maxX - inset - 28, y: top + 8, width: 28, height: 28)
                nodes.append(.init(id: "reader.close", rect: button, clip: area, style: .button, text: "×",
                                   role: .button, label: "Close session", identifier: "vapor.reader.close",
                                   target: .init(id: "reader.close", epoch: data.epoch, intent: .close, session: data.id)))
            }
            var bottom = area.maxY
            var footer: [Node] = []
            defer { nodes.append(contentsOf: footer) }
            if let draft = data.composer, width >= 196, area.height >= ReplyLayout.minimumReaderHeight {
                let contentWidth = available - ReplyLayout.leading - ReplyLayout.trailing - 2 * ReplyLayout.padding
                let natural = measured(Self.editorID, draft.draft, .editor, contentWidth, measure: measure)
                let noteHeight: CGFloat
                if !draft.note.isEmpty {
                    noteHeight = min(60, measured("composer.note", draft.note, .muted, available, measure: measure))
                } else {
                    noteHeight = 0
                    lines["composer.note"] = nil
                }
                let height = min(max(72, min(area.height * 0.35, 212)), max(106, natural + ReplyLayout.top + ReplyLayout.bar))
                let below: CGFloat = noteHeight > 0 ? noteHeight + 16 : 10
                let box = CGRect(x: x + inset, y: area.maxY - height - below, width: available, height: height)
                bottom = box.minY - 10
                footer.append(.init(id: Self.editorID, rect: box, clip: area, style: .editor,
                                   text: draft.draft, maxLines: 0, role: .editor, label: draft.placeholder,
                                   identifier: "vapor.session.input.editor",
                                   target: .init(id: Self.editorID, epoch: draft.epoch, intent: .edit, session: data.id)))
                let send = ReplyLayout.sendBox(box)
                let left = CGRect(x: box.minX + 12, y: send.minY, width: send.minX - box.minX - 18, height: send.height)
                let count = draft.draft.utf8.count
                if let limit = draft.byteLimit, limit - count < 80 {
                    footer.append(.init(id: "composer.bytes", rect: left, clip: box, style: .muted,
                                       text: "\(count)/\(limit)", role: .text, label: "\(count) of \(limit) bytes",
                                       identifier: "vapor.session.input.bytes"))
                } else if draft.queues && left.width >= 148 {
                    footer.append(.init(id: "composer.wait", rect: left, clip: box, style: .muted,
                                       text: "Waits up to 1 hour", role: .text,
                                       label: "Waits up to 1 hour for an empty prompt."))
                }
                let enabled = draft.canSubmit && !submitted
                footer.append(.init(id: "composer.send", rect: send, clip: box,
                                   style: enabled ? .primaryButton : .button,
                                   text: draft.action + "  ↵", role: .button, label: draft.action,
                                   identifier: "vapor.session.input.send",
                                   target: .init(id: "composer.send", epoch: draft.epoch, intent: .send,
                                                 edit: draft.edit, session: data.id),
                                   enabled: enabled))
                if noteHeight > 0 {
                    let note = CGRect(x: box.minX, y: box.maxY + 6, width: box.width, height: noteHeight)
                    footer.append(.init(id: "composer.note", rect: note, clip: area, style: .muted,
                                       text: draft.note, maxLines: 0, role: .text, label: draft.note,
                                       identifier: "vapor.session.input.notice"))
                }
            } else {
                lines[Self.editorID] = nil
                lines["composer.note"] = nil
            }
            let body = CGRect(x: x + inset, y: top + header, width: available,
                              height: max(0, bottom - top - header))
            guard !body.isEmpty else { return }
            var flow: [Node] = []
            var y = body.minY + 6
            let pendingRequest = data.preview?.originalRequest ?? data.preview?.request?.text
            if !data.launchPrompt.isEmpty, pendingRequest?.utf8.elementsEqual(data.launchPrompt.utf8) != true {
                let w = max(40, min(body.width - 24, body.width * 0.84))
                // The conversation opens at the latest result. Keep the
                // opening request scrollable to its first and last line.
                let h = measured("prompt", data.launchPrompt, .request, w, measure: measure)
                let bubble = CGRect(x: body.maxX - w - 24, y: y, width: w + 24, height: h + 16)
                flow.append(.init(id: "bubble", rect: bubble, clip: body, style: .requestBubble))
                flow.append(.init(id: "prompt", rect: bubble.insetBy(dx: 12, dy: 8), clip: body, style: .request,
                                  text: data.launchPrompt, maxLines: 0, role: .text, label: "Opening request",
                                  identifier: "vapor.reader.prompt"))
                y = bubble.maxY + 16
            } else {
                lines["prompt"] = nil
            }
            // spec[impl session.summary.generated+2]
            // Put chapter context above the latest turn. Attribute the
            // response once, even when both summaries use the same words.
            let labeled = data.hasWindowHeader && !data.speaker.isEmpty
            let hasAnswer = !data.latest.isEmpty
            let chapter = data.chapter.utf8.elementsEqual(data.latest.utf8) ? "" : data.chapter
            let source = hasAnswer ? data.sourceLabel : "Summary"
            let speaker = source.isEmpty ? data.speaker : data.speaker + "  ·  " + source
            var messages: [(ID, String, Style, String, Passage?)] = []
            if let title = data.chapterTitle, title != data.chapter, title != data.latest,
               title != data.completed?.passage.text {
                messages.append(("chapter.title", title, .title, "Current chapter", data.titleText))
            }
            if hasAnswer, !chapter.isEmpty {
                messages.append(("chapter", chapter, labeled ? .context : .label, "Chapter summary", data.chapterText))
            }
            // spec[impl session.timeline.live-history] spec[impl summary.final.fallback]
            if let completed = data.completed {
                let turn = "Turn \(completed.number)"
                let label = completed.generated ? turn + "  ·  Summary" : turn
                messages.append(("turn.label", label, .muted, label, nil))
                messages.append(("turn.summary", completed.passage.text, .body, turn, completed.passage))
            }
            if labeled, hasAnswer || !chapter.isEmpty {
                messages.append(("speaker", speaker, .muted, speaker, nil))
            } else if hasAnswer {
                messages.append(("turn", data.latestLabel, .muted, "Latest turn", nil))
            }
            if hasAnswer {
                messages.append(("response", data.latest, .body, data.latestLabel.isEmpty ? "Response" : data.latestLabel, data.responseText))
            } else if !chapter.isEmpty {
                messages.append(("chapter", chapter, labeled ? .body : .label, "Chapter summary", data.chapterText))
            }
            // spec[impl summary.pending.original] spec[impl summary.pending.accessible]
            // Keep the completed turn while the host permits the new originals.
            // The progress label stands on its own if either side is missing.
            if let preview = data.preview {
                if let request = preview.request {
                    messages.append(("pending.request", request.text, .request, "Request", request))
                }
                let status = "Summarizing turn \(preview.turn)"
                messages.append((Self.pendingStatus, status, .muted, status, nil))
                if let reply = preview.response {
                    messages.append(("pending.response", reply.text, .body, "Response", reply))
                }
            } else if let turn = data.summaryGap {
                let notice = "No summary yet for turn \(turn)."
                messages.append(("summary.gap", notice, .muted, notice, nil))
            }
            for id in ["chapter.title", "chapter", "turn.label", "turn.summary", "speaker", "turn", "response",
                       "pending.request", Self.pendingStatus, "pending.response", "summary.gap"]
                where !messages.contains(where: { $0.0 == id }) {
                lines[id] = nil
            }
            for (id, value, style, label, passage) in messages {
                guard !value.isEmpty else { lines[id] = nil; continue }
                let text = passage?.text ?? value
                let request = style == .request
                let w = request ? max(40, min(body.width - 24, body.width * 0.84)) : body.width
                let h = measured(id, text, style, w, passage: passage, typeset: typeset, measure: measure)
                var rect = CGRect(x: body.minX, y: y, width: w, height: h)
                if request {
                    let bubble = CGRect(x: body.maxX - w - 24, y: y, width: w + 24, height: h + 16)
                    flow.append(.init(id: "pending.bubble", rect: bubble, clip: body, style: .requestBubble))
                    rect = bubble.insetBy(dx: 12, dy: 8)
                }
                flow.append(.init(id: id, rect: rect, clip: body, style: style, text: text,
                                  maxLines: 0, role: .text,
                                  label: label, identifier: "vapor.reader." + id, passage: passage))
                y = rect.maxY + (request ? 20 : (style == .muted || style == .title ? 3 : 12))
            }
            if !data.outgoing.isEmpty, pendingRequest?.utf8.elementsEqual(data.outgoing.utf8) != true {
                let w = max(40, min(body.width - 24, body.width * 0.84))
                let h = measured("outgoing", data.outgoing, .request, w, measure: measure)
                let bubble = CGRect(x: body.maxX - w - 24, y: y, width: w + 24, height: h + 16)
                flow.append(.init(id: "sent", rect: bubble, clip: body, style: .requestBubble))
                flow.append(.init(id: "outgoing", rect: bubble.insetBy(dx: 12, dy: 8), clip: body, style: .request,
                                  text: data.outgoing, maxLines: 0, role: .text, label: "Your reply",
                                  identifier: "vapor.session.input.outgoing"))
                y = bubble.maxY + 16
            } else {
                lines["outgoing"] = nil
            }
            let more = CGRect(x: body.minX, y: y, width: min(78, body.width), height: 27)
            flow.append(.init(id: "reader.inspect", rect: more, clip: body, style: .button, text: "History",
                              role: .button, label: "History and details", identifier: "vapor.reader.inspect",
                              target: .init(id: "reader.inspect", epoch: data.epoch, intent: .inspect, session: data.id)))
            var end = more.maxY
            if data.canCheckSummaries {
                let width = min(148, body.width)
                let beside = more.maxX + 8 + width <= body.maxX
                let check = CGRect(x: beside ? more.maxX + 8 : body.minX, y: beside ? y : more.maxY + 6,
                                   width: width, height: width < 132 ? 42 : 27)
                flow.append(.init(id: "reader.summaries", rect: check, clip: body, style: .button,
                                  text: "Check summaries", maxLines: width < 132 ? 2 : 1, role: .button,
                                  label: "Check summaries on this Mac", identifier: "vapor.reader.summaries",
                                  target: .init(id: "reader.summaries", epoch: data.epoch,
                                                intent: .action("summaries"), session: data.id)))
                end = check.maxY
            }
            let summaryStart = navigate(data, body: body, flow: &flow, end: &end)
            // A late chapter can move the whole reply. While the reader is
            // partway through a paragraph, keep that paragraph at the same
            // depth. The top and the live end keep their usual behavior.
            let followsTail = offset >= limit
            if !followsTail, offset > 0, let reading,
               let row = flow.first(where: { $0.id == reading.id && $0.passage?.revision == reading.revision }) {
                offset += (row.rect.minY - body.minY) - reading.start
            }
            limit = max(0, end + 12 - body.maxY)
            if let jump, let summaryStart, jump.revision == data.firstSummary?.revision {
                offset = jump.latest ? limit : min(limit, summaryStart)
            } else {
                offset = followsTail ? limit : min(max(0, offset), limit)
            }
            reading = nil
            for var node in flow {
                let start = node.rect.minY - body.minY
                node.rect.origin.y -= offset
                guard node.rect.intersects(body) else { continue }
                // A label can move to a newer reply without changing its
                // name. Anchor to the paragraph and its specific revision.
                if offset > 0, offset < limit, reading == nil, node.role == .text,
                   node.style != .muted, node.style != .title {
                    reading = (node.id, node.passage?.revision, start)
                }
                nodes.append(node)
                guard let passage = node.passage, let line = lines[node.id] else { continue }
                for caption in line.captions {
                    let visible = caption.fragments.compactMap { local -> CGRect? in
                        let part = local.offsetBy(dx: node.rect.minX, dy: node.rect.minY).intersection(node.visibleRect)
                        return part.isEmpty || part.isInfinite ? nil : part
                    }
                    guard !visible.isEmpty else { continue }
                    let rect = visible.reduce(CGRect.null) { $0.union($1) }
                    let target = Target(id: caption.id, epoch: data.epoch, intent: .action("review"),
                                        edit: passage.revision, session: data.id)
                    nodes.append(.init(id: caption.id, rect: rect, clip: node.clip, style: .label, role: .link,
                                       label: caption.label, identifier: "vapor.markdown.link", target: target,
                                       link: .init(passage: passage, run: caption.index, fragments: visible)))
                }
            }
        }
    }
}
