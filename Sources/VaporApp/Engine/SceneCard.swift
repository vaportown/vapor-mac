// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CoreGraphics
import Foundation

extension VaporScene.Card {
    static func key(_ id: String) -> String { "card." + id }

    // spec[impl session.grid.identity] spec[impl session.grid.cell-content+3]
    /// The six sizes are the same ones offered by the window's zoom control.
    /// The maximum line counts are part of the cell, not measured from a row.
    func place(_ rect: CGRect, clip: CGRect, selected: Bool, hovered: Bool, into nodes: inout [VaporScene.Node]) {
        let key = Self.key(id)
        let address = VaporScene.Target(id: key, epoch: epoch, intent: .select(id))
        let report = detail == status ? "" : detail
        let secondary = !latestResult.isEmpty && latestResult != report ? latestResult : supplement
        let extra = secondary == report || secondary == status ? "" : secondary
        let accessible = [title, project, status, model, host, report, extra].filter { !$0.isEmpty }.joined(separator: ", ")
        let background: VaporScene.Ornament? = state.isEmpty ? nil : .card(status: state, topic: topic, slot: slot)
        nodes.append(.init(id: key, rect: rect, clip: clip, style: selected ? .selectedCard : .card,
                           role: .button, label: accessible, identifier: "vapor.grid.cell." + id,
                           target: address, selected: selected, ornament: background))

        let list = rect.height == 52
        let tiny = rect.height == 59
        let tile = tiny || rect.height == 82
        let compact = rect.height == 72
        let large = rect.height > 144
        let pad: CGFloat = tiny ? 5 : tile ? 7 : 10
        let area = rect.insetBy(dx: min(pad, rect.width / 5), dy: tiny ? 3 : tile ? 6 : list ? 7 : 9)
        let mask = clip.intersection(area)
        guard !mask.isEmpty else { return }
        func draw(_ name: String, _ value: String, _ style: VaporScene.Style,
                  x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat, lines: Int = 1,
                  art: VaporScene.Ornament? = nil, motion: VaporScene.Motion? = nil) {
            let span = min(w, area.width - x)
            guard span > 0, !value.isEmpty || art != nil else { return }
            let box = CGRect(x: area.minX + x, y: area.minY + y, width: span, height: h)
            if box.intersects(mask) {
                nodes.append(.init(id: name + key, rect: box, clip: mask, style: style, text: value,
                                   maxLines: lines, ornament: art, motion: motion))
            }
        }

        let side: CGFloat = visual == nil ? 0 : large ? 32 : tiny ? 16 : compact || list || tile ? 18 : 24
        if let visual {
            draw("icon.", "", .label, x: 0, y: 0, w: side + 1.5, h: side + 1.5, art: visual)
        }
        let leading = side == 0 ? 0 : side + (tile ? 4 : 7)
        let emphasis: VaporScene.Style = state == "working" || needsYou ? .status : .muted
        // spec[impl session.grid.zoom] spec[impl session.grid.activity]
        // A single result line belongs to the last permitted answer, even
        // when a newer turn, a question, or a pull request has its own status.
        let menuWidth: CGFloat = hovered ? 29 : 0
        let result = latestResult.isEmpty ? report : latestResult
        // spec[impl summary.pending.original] spec[impl session.grid.activity]
        // At small sizes the previous answer can occupy the only result line.
        // Underline the pending status in that case, never the old answer.
        let showsOriginal = !tiny && (!tile && !compact && !list || latestResult.isEmpty) && !report.isEmpty
        let pending: VaporScene.Motion? = showingPreview && showsOriginal ? .summarizing : nil
        let progressMark: VaporScene.Motion? = isSwitching ? .switching :
            (summaryStatus && !showsOriginal ? .summarizing : nil)
        let sweep = selected && !showingPreview && !needsYou && !isSwitching ? titleMotion : nil
        if tile {
            let text = tiny ? latestResult : result
            let lines = tiny && !text.isEmpty ? 1 : 2
            draw("state.", status, emphasis, x: leading, y: 1, w: area.width - leading - menuWidth, h: 16,
                 motion: progressMark)
            draw("title.", title, .title, x: 0, y: tiny ? 18 : 20, w: area.width - menuWidth,
                 h: CGFloat(lines * 17), lines: lines, motion: sweep)
            draw("detail.", text, .muted, x: 0, y: tiny ? 36 : 55, w: area.width, h: 15, motion: pending)
        } else {
            let small = compact || list
            let progress = small && (hasProgress || needsYou || state == "working")
            let tag = progress ? status : (hovered ? "" : age)
            let head = area.width - leading - menuWidth
            let tagWidth: CGFloat = min(head * 0.43, CGFloat(min(tag.utf8.count, 26)) * 6.8 + 3)
            draw("title.", title, .title, x: leading, y: 0, w: head - (tag.isEmpty ? 0 : tagWidth + 6),
                 h: list ? 17 : 34, lines: list ? 1 : 2, motion: sweep)
            draw("tag.", tag, progress ? emphasis : .muted,
                 x: area.width - menuWidth - tagWidth, y: 1, w: tagWidth, h: 16, motion: progress ? progressMark : nil)
            let y: CGFloat = list ? 20 : compact ? 36 : 40
            var x: CGFloat = list ? leading : 0
            let end = area.width - (list ? menuWidth : 0)
            if !project.isEmpty, !small || result.isEmpty || end - x >= 120 {
                let length = CGFloat(min(project.utf8.count, 22)) * 7.1 + 23
                let width = min(150, (end - x) * (small ? 0.42 : 0.51), length)
                draw("chip.", project, .label, x: x, y: y, w: width, h: 18, art: .chip(slot))
                x += width + 6
            }
            if small {
                let value = result.isEmpty ? (progress ? model : status) : result
                draw("detail.", value, .muted, x: x, y: y + 1, w: end - x, h: 16, motion: pending)
            } else {
                if !provider.isEmpty && area.width > x + 14 {
                    draw("provider.", "", .label, x: x, y: y + 3, w: 12, h: 12, art: .provider(provider))
                    x += 16
                }
                let text = [status, model, host].filter { !$0.isEmpty }.joined(separator: "  ")
                draw("state.", text, emphasis, x: x, y: y + 1, w: area.width - x, h: 16, motion: progressMark)
                let rows = large ? 5 : 2
                let extraLines = extra.isEmpty ? 0 : (large ? 2 : 1)
                let first = report.isEmpty ? 0 : rows - extraLines
                if first > 0 {
                    draw("detail.", report, .label, x: 0, y: 64, w: area.width, h: CGFloat(17 * first),
                         lines: first, motion: pending)
                }
                if extraLines > 0 {
                    draw("more.", extra, .muted, x: 0, y: 64 + CGFloat(17 * first),
                         w: area.width, h: CGFloat(16 * extraLines), lines: extraLines)
                }
            }
        }
        if hovered {
            let button = CGRect(x: rect.maxX - 32, y: rect.minY + 3, width: 28, height: 28)
            let node = "menu." + key
            nodes.append(.init(id: node, rect: button, clip: clip, style: .button, text: "…",
                               role: .button, label: "Actions for " + title, identifier: "vapor.grid.cell." + id + ".menu",
                               target: .init(id: node, epoch: epoch, intent: .action("menu"), session: id)))
        }
    }
}
