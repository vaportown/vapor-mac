// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import VaporMacCore
import VaporUI

/// Draws the menu bar "Needs you" badge: a filled amber capsule with the number of sessions
/// waiting on the person. It is large enough to read at a glance next to the template icon
/// and keeps its colour on light and dark menu bars (the icon itself stays a template image).
enum StatusItemBadge {
    static let height: CGFloat = 16
    static let fill = NSColor(srgbRed: 1.0, green: 0.62, blue: 0.04, alpha: 1.0)
    static let ink = NSColor(srgbRed: 0.10, green: 0.07, blue: 0.0, alpha: 1.0)

    static func image(count: Int) -> NSImage {
        let text = TaskPresentation.badgeText(count: count) as NSString
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .bold)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: ink]
        let textSize = text.size(withAttributes: attributes)
        let width = max(height, ceil(textSize.width) + 9)
        let size = NSSize(width: width, height: height)
        let image = NSImage(size: size, flipped: false) { rect in
            fill.setFill()
            NSBezierPath(roundedRect: rect, xRadius: height / 2, yRadius: height / 2).fill()
            let origin = NSPoint(
                x: (rect.width - textSize.width) / 2,
                y: (rect.height - textSize.height) / 2 + 0.5
            )
            text.draw(at: origin, withAttributes: attributes)
            return true
        }
        image.isTemplate = false
        return image
    }

    /// Title for the status item button: a small gap, then the badge centred on the icon.
    static func title(count: Int) -> NSAttributedString {
        title(count: count, recording: false)
    }

    /// The recording mark, then the count badge when sessions wait on the person.
    static func title(count: Int?, recording: Bool) -> NSAttributedString {
        let title = NSMutableAttributedString(string: "\u{2009}")
        if recording {
            let mark = NSTextAttachment()
            let dot = recordingMark()
            mark.image = dot
            mark.bounds = NSRect(x: 0, y: -0.5, width: dot.size.width, height: dot.size.height)
            title.append(NSAttributedString(attachment: mark))
            if count != nil { title.append(NSAttributedString(string: "\u{2009}")) }
        }
        if let count {
            let attachment = NSTextAttachment()
            let badge = image(count: count)
            attachment.image = badge
            attachment.bounds = NSRect(x: 0, y: -3.5, width: badge.size.width, height: badge.size.height)
            title.append(NSAttributedString(attachment: attachment))
        }
        return title
    }

    static let recordingFill = NSColor.systemRed

    /// A red dot while the microphone is open. Not a template, so it keeps its colour.
    static func recordingMark() -> NSImage {
        let size = NSSize(width: 8, height: 8)
        let image = NSImage(size: size, flipped: false) { rect in
            recordingFill.setFill()
            NSBezierPath(ovalIn: rect).fill()
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = "Recording"
        return image
    }
}
