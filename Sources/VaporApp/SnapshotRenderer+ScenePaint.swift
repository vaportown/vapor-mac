// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import AppKit

extension SnapshotRenderer {
    /// AppKit can populate accessibility and layout before a child layer paints.
    /// Read the same 2x pixels written to the artifact, never a second render.
    static func verifyScenePaint(_ image: NSBitmapImageRep, in root: NSView, checkpoint: String) throws {
        let required: [(String, Int)]
        switch checkpoint {
        case "scene-sessions.png": required = [("title.card.", 2)]
        case "scene-missing.png", "scene-excerpt.png": required = [("response", 1), ("reader.summaries", 1)]
        case "scene-reply.png": required = [("response", 1), ("chapter", 2)]
        case "scene-pending.png": required = [("response", 1), ("pending.request", 1), ("pending.response", 1)]
        case "scene-newer-reply.png":
            required = [("turn.summary", 1), ("response", 1), ("summary.gap", 1), ("reader.summaries", 1)]
        case "scene-summary-gap.png": required = [("response", 1), ("summary.gap", 1), ("reader.summaries", 1)]
        case "scene-live.png", "scene-reopened.png": required = [("response", 1)]
        case "scene-original-retry.png": required = [("response", 1), ("response.original.label", 1)]
        case "scene-original.png": required = [("response", 1), ("response.original.text", 1)]
        case "scene-turns-retry.png": required = [("response", 1), ("earlier.status", 1)]
        case "scene-turns.png": required = [("earlier.body.", 3), ("response", 1)]
        case "scene-submitted.png": required = [("outgoing", 1)]
        case "scene-steer-320.png", "scene-steer-560.png":
            required = [("response", 1), ("composer.steer", 1), ("composer.send", 1)]
        case "scene-steered-320.png", "scene-steered-560.png": required = [("response", 1), ("outgoing", 1)]
        case "reply-position.png", "reply-chapter.png", "reply-withdrawn.png": required = [("response", 1)]
        case "reply-start.png": required = [("prompt", 1), ("response", 1)]
        case "reply-brief.png": required = [("prompt", 1), ("chapter.title", 1), ("response", 1)]
        case "reply-opening.png": required = [("prompt", 1)]
        case "scene-menu-reading.png", "scene-menu-returned.png": required = [("menu.title", 2)]
        default: return // The contextual overlays deliberately obscure the content.
        }
        guard let window = root.window, !window.isVisible, !window.isKeyWindow, !root.bounds.isEmpty,
              image.pixelsWide == Int(root.bounds.width) * 2,
              image.pixelsHigh == Int(root.bounds.height) * 2 else {
            throw failure("Scene proof needs the hidden 2x capture.")
        }
        for (key, minimum) in required {
            try verifyLabel(key, count: minimum, in: root, image: image, checkpoint: checkpoint)
        }
    }

    private static func verifyLabel(_ key: String, count minimum: Int, in root: NSView,
                                    image: NSBitmapImageRep, checkpoint: String) throws {
        var bands = [CGRect]()
        func collect(_ view: NSView) {
            guard !view.isHidden, view.alphaValue > 0 else { return }
            guard let scene = view as? VaporSceneView else {
                for child in view.subviews { collect(child) }
                return
            }
            for slot in scene.slots.values where slot.node.id.hasPrefix(key) {
                // A disclosure under response.original can paint correctly
                // even when the summary itself is completely missing.
                if key == "response", slot.node.id != key { continue }
                guard slot.layout != nil, !slot.node.text.isEmpty else { continue }
                let clip = slot.clip.frame.intersection(scene.visibleRect).intersection(scene.bounds)
                guard clip.width > 36, clip.height >= 12, !clip.isInfinite else { continue }
                let row = scene.convert(clip, to: root).intersection(root.bounds)
                guard row.width > 36, row.height >= 12 else { continue }
                let x = row.minX - root.bounds.minX
                let y = root.isFlipped ? row.minY - root.bounds.minY : root.bounds.maxY - row.maxY
                bands.append(CGRect(x: x * 2, y: y * 2, width: row.width * 2, height: row.height * 2))
            }
        }
        collect(root)
        bands.sort { $0.minY == $1.minY ? $0.minX < $1.minX : $0.minY < $1.minY }
        guard bands.lazy.filter({ hasTextEdges(in: $0, image: image) }).prefix(minimum).count == minimum else {
            throw failure("No visible lettering in " + checkpoint + " for " + key)
        }
    }

    /// Two scan lines must cross multiple strokes. A flat background, clipped
    /// edge, or single contrasting border cannot stand in for a label.
    private static func hasTextEdges(in band: CGRect, image: NSBitmapImageRep) -> Bool {
        let x0 = max(0, Int(ceil(band.minX)) + 2)
        let y0 = max(0, Int(ceil(band.minY)) + 1)
        let x1 = min(image.pixelsWide, Int(band.maxX), x0 + 360)
        let y1 = min(image.pixelsHigh, Int(band.maxY), y0 + 70)
        guard x0 < x1, y0 < y1 else { return false }
        var rows = 0
        for y in stride(from: y0, to: y1, by: 2) {
            var previous: CGFloat?
            var edges = 0
            for x in stride(from: x0, to: x1, by: 2) {
                guard let pixel = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                      pixel.alphaComponent > 0.8 else { previous = nil; continue }
                let value = pixel.brightnessComponent
                if let previous, abs(previous - value) > 0.22 { edges += 1 }
                if edges >= 6 { rows += 1; break }
                previous = value
            }
            if rows >= 2 { return true }
        }
        return false
    }
}
#endif
