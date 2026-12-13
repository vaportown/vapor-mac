// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI

/// Keep actions in reading and keyboard order. Move a whole control to the
/// next line before asking its label to wrap. One instance owns each action.
struct VaporActionRow: Layout {
    var spacing: CGFloat = 8

    struct Cache {
        var natural: [CGSize]
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache(natural: subviews.map { $0.sizeThatFits(.unspecified) })
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        arrangement(proposal.width, subviews, cache).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let result = arrangement(bounds.width, subviews, cache)
        for (index, rect) in result.frames.enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + rect.minX, y: bounds.minY + rect.minY),
                                  anchor: .topLeading, proposal: ProposedViewSize(rect.size))
        }
    }

    private func arrangement(_ width: CGFloat?, _ subviews: Subviews, _ cache: Cache) -> Arrangement {
        let limit = max(0, width ?? .infinity)
        var sizes = cache.natural
        for index in sizes.indices where sizes[index].width > limit {
            sizes[index] = subviews[index].sizeThatFits(ProposedViewSize(width: limit, height: nil))
        }
        return Arrangement(sizes, width: limit, spacing: spacing)
    }

    struct Arrangement {
        var frames: [CGRect] = []
        var size = CGSize.zero

        init(_ controls: [CGSize], width: CGFloat, spacing: CGFloat) {
            var x: CGFloat = 0
            var y: CGFloat = 0
            var first = 0
            for control in controls {
                if x > 0 && x + control.width > width {
                    center(rowFrom: first, top: y)
                    first = frames.count
                    x = 0
                    y = size.height + spacing
                }
                let frame = CGRect(origin: CGPoint(x: x, y: y), size: control)
                frames.append(frame)
                size.width = max(size.width, frame.maxX)
                size.height = max(size.height, frame.maxY)
                x = frame.maxX + spacing
            }
            center(rowFrom: first, top: y)
        }

        private mutating func center(rowFrom first: Int, top: CGFloat) {
            let height = size.height - top
            for index in first..<frames.count {
                frames[index].origin.y += (height - frames[index].height) / 2
            }
        }
    }
}
