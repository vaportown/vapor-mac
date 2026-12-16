// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import AppKit
import SwiftUI

// spec[impl markdown.link.person-opens] spec[impl markdown.link.target-shown]
final class MarkdownLinkView: NSTextView, @MainActor NSLayoutManagerDelegate {
    weak var menus: VaporOverlayCoordinator?
    var openLink: OpenURLAction?
    var revealLink: OpenURLAction?
    weak var previews: MarkdownLinkPreviews? {
        didSet {
            if oldValue !== previews {
                stopTrackingLink()
                previews?.observe(self)
                needsDisplay = true
            }
        }
    }
    private var spans = [MarkdownParagraph.Span]()
    private var style: MarkdownTextStyle?
    private var enabled = true
    private(set) var chips = [MarkdownChip]()
    private var fragments = [Int: [CGRect]]()
    private weak var trackedClip: NSClipView?
    private var tracking: NSTrackingArea?
    private var pressed: (index: Int, point: CGPoint, dragged: Bool)?
    private var active: (index: Int, id: String)?
    private var previewed: String?

    func install(_ spans: [MarkdownParagraph.Span], style: MarkdownTextStyle, enabled: Bool) {
        if !enabled { stopTrackingLink() }
        self.enabled = enabled
        guard self.spans != spans || self.style != style else { return }
        stopTrackingLink()
        self.spans = spans
        self.style = style
        chips.removeAll(keepingCapacity: true)
        fragments.removeAll(keepingCapacity: true)
        let text = NSMutableAttributedString()
        for span in spans {
            let attributes = style.attributes(for: span)
            if let link = span.link {
                chips.append(MarkdownChip(link: link, label: span.run.text, attributes: attributes, size: style.size, in: text))
            } else {
                text.append(NSAttributedString(string: span.run.text, attributes: attributes))
            }
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        text.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: text.length))
        textStorage?.setAttributedString(text)
        invalidateIntrinsicContentSize()
        window?.invalidateCursorRects(for: self)
        needsDisplay = true
    }

    // Keep a short label on one line when the next line has room. A
    // longer path still uses the normal line breaker of the text system.
    func layoutManager(_ layoutManager: NSLayoutManager, shouldBreakLineByWordBeforeCharacterAt index: Int) -> Bool {
        guard let container = textContainer else { return true }
        return !chips.contains { chip in
            chip.range.location < index && index < NSMaxRange(chip.range) && chip.width <= container.containerSize.width
        }
    }

    private func layoutText(width outerWidth: CGFloat) {
        guard let container = textContainer, let layout = layoutManager else { return }
        let width = max(1, outerWidth - 2 * textContainerInset.width)
        if container.containerSize.width != width {
            container.containerSize = CGSize(width: width, height: .greatestFiniteMagnitude)
        }
        layout.ensureLayout(for: container)
    }

    func measure(_ proposed: CGFloat?) -> CGSize {
        guard let container = textContainer, let layout = layoutManager else { return .zero }
        let width = max(1, min(proposed ?? 100_000, 100_000))
        layoutText(width: width)
        let rect = layout.usedRect(for: container)
        return CGSize(width: proposed?.isFinite == true ? width : ceil(rect.maxX) + 2 * textContainerInset.width,
                      height: ceil(rect.maxY))
    }

    override func setFrameSize(_ newSize: NSSize) {
        if frame.size.width != newSize.width {
            fragments.removeAll(keepingCapacity: true)
            stopTrackingLink()
        }
        super.setFrameSize(newSize)
        if newSize.width > 0 { layoutText(width: newSize.width) }
    }

    func rects(for index: Int) -> [CGRect] {
        if let ready = fragments[index] { return ready }
        guard chips.indices.contains(index), bounds.width > 0,
              let layout = layoutManager, let container = textContainer else { return [] }
        layoutText(width: bounds.width)
        let result = chips[index].rects(in: layout, container: container).map {
            $0.offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
        }
        fragments[index] = result
        return result
    }

    func hit(_ point: CGPoint) -> (index: Int, rect: CGRect)? {
        guard enabled, visibleRect.contains(point) else { return nil }
        for index in chips.indices {
            if let rect = rects(for: index).first(where: { $0.contains(point) }) { return (index, rect) }
        }
        return nil
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let style else { return }
        layoutText(width: max(1, bounds.width))
        for index in chips.indices {
            let hovering = index == active?.index
            let tint = hovering ? style.accent : style.ink
            for (line, rect) in rects(for: index).enumerated() where dirtyRect.intersects(rect) {
                let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0, dy: 1), xRadius: 4, yRadius: 4)
                tint.withAlphaComponent(hovering ? 0.17 : 0.075).setFill()
                path.fill()
                tint.withAlphaComponent(hovering ? 0.65 : 0.18).setStroke()
                path.lineWidth = 0.6
                path.stroke()
                if line == 0 { drawMark(chips[index], in: rect, style: style) }
            }
        }
        super.draw(dirtyRect)
    }

    private func drawMark(_ chip: MarkdownChip, in rect: CGRect, style: MarkdownTextStyle) {
        let link = chip.link
        let size = style.size - 1
        let box = CGRect(x: rect.minX + 4, y: rect.midY - size / 2, width: size, height: size)
        if let request = chip.request, case .icon(let image) = previews?.cached(request) {
            NSImage(cgImage: image, size: box.size).draw(in: box, from: .zero, operation: .sourceOver,
                                                        fraction: 1, respectFlipped: true, hints: nil)
            return
        }
        if link.url.host()?.lowercased() == "vapor.town", let context = NSGraphicsContext.current?.cgContext {
            context.saveGState()
            context.setFillColor(style.ink.cgColor)
            for part in [VaporMarkShape.Part.left, .right, .middle] {
                context.addPath(VaporMarkShape(part: part).path(in: box).cgPath)
                context.fillPath()
            }
            context.restoreGState()
            return
        }
        let font = NSFont(name: VaporFontRegistry.regularPostScriptName, size: size)
        let icon = font == nil ? "↗" : (link.forge?.glyph ?? VaporGlyph.globe.rawValue)
        let attrs: [NSAttributedString.Key: Any] = [.font: font ?? .systemFont(ofSize: size), .foregroundColor: style.ink]
        let measured = icon.size(withAttributes: attrs)
        icon.draw(at: CGPoint(x: box.midX - measured.width / 2, y: box.midY - measured.height / 2), withAttributes: attrs)
    }

    // Restore whole destinations on copy. Partial selections keep just the
    // selected characters, without the padding on either side of a chip.
    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }

    override func writeSelection(to pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        let range = selectedRange()
        guard type == .string, range.length > 0 else { return false }
        let result = NSMutableString(string: (string as NSString).substring(with: range))
        for chip in chips.reversed() {
            let overlap = NSIntersectionRange(chip.range, range)
            guard overlap.length > 0 else { continue }
            let label = NSRange(location: chip.range.location + 1, length: chip.range.length - 2)
            let selected = NSIntersectionRange(label, range)
            let value = selected == label ? chip.link.url.absoluteString : (string as NSString).substring(with: selected)
            result.replaceCharacters(in: NSRange(location: overlap.location - range.location, length: overlap.length), with: value)
        }
        return pasteboard.setString(result as String, forType: .string)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .inVisibleRect, .activeAlways],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        guard enabled else { return }
        for index in chips.indices {
            for rect in rects(for: index) { addCursorRect(rect, cursor: .pointingHand) }
        }
    }

    override func mouseMoved(with event: NSEvent) {
        // The tracking area still receives moves underneath a pinned card.
        // Let the overlay own the pointer until the person acts or dismisses it.
        guard menus?.isMenuOpen != true else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard let hit = hit(point) else {
            stopTrackingLink()
            super.mouseMoved(with: event)
            return
        }
        NSCursor.pointingHand.set()
        if active?.index != hit.index || menus?.hoverCard?.id != active?.id {
            show(hit.index, rect: hit.rect, pinned: false)
        }
    }

    override func mouseExited(with event: NSEvent) {
        if menus?.hoverCard?.interactive != true { stopTrackingLink() }
        super.mouseExited(with: event)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if window !== newWindow { stopTrackingLink() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let hit = hit(point) else {
            stopTrackingLink()
            super.mouseDown(with: event)
            return
        }
        if event.modifierFlags.contains(.control) {
            show(hit.index, rect: hit.rect, pinned: true)
            return
        }
        pressed = (hit.index, point, false)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let press = pressed else { super.mouseDragged(with: event); return }
        let point = convert(event.locationInWindow, from: nil)
        guard press.dragged || hypot(point.x - press.point.x, point.y - press.point.y) > 3 else { return }
        hideCard()
        pressed?.dragged = true
        window?.makeFirstResponder(self)
        let first = characterIndexForInsertion(at: press.point)
        let last = characterIndexForInsertion(at: point)
        setSelectedRange(NSRange(location: min(first, last), length: abs(last - first)))
    }

    override func mouseUp(with event: NSEvent) {
        guard let press = pressed else { super.mouseUp(with: event); return }
        pressed = nil
        let point = convert(event.locationInWindow, from: nil)
        guard !press.dragged, let hit = hit(point), hit.index == press.index else { return }
        if let active, active.index == hit.index, previewed == active.id, menus?.hoverCard?.id == active.id {
            let link = chips[hit.index].link
            stopTrackingLink()
            openLink?(link.url)
        } else {
            show(hit.index, rect: hit.rect, pinned: true)
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        if let hit = hit(convert(event.locationInWindow, from: nil)) {
            show(hit.index, rect: hit.rect, pinned: true)
        } else {
            super.rightMouseDown(with: event)
        }
    }

    @objc private func didScroll(_ notification: Notification) { stopTrackingLink() }

    func stopTrackingLink() {
        pressed = nil
        hideCard()
    }

    private func hideCard() {
        guard let active else { return }
        self.active = nil
        previewed = nil
        if let trackedClip {
            NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: trackedClip)
            self.trackedClip = nil
        }
        menus?.hideHoverCard(id: active.id)
        needsDisplay = true
    }

    private func show(_ index: Int, rect: CGRect, pinned: Bool) {
        stopTrackingLink()
        let link = chips[index].link
        guard let menus, !menus.isMenuOpen, let host = menus.hostHandle.view,
              window != nil, window === host.window, host.bounds.width > 40 else {
            if pinned { revealLink?(link.url) }
            return
        }
        let target = convert(rect, to: host)
        let anchor = CGRect(x: target.minX - host.bounds.minX,
                            y: host.isFlipped ? target.minY - host.bounds.minY : host.bounds.maxY - target.maxY,
                            width: target.width, height: target.height)
        let id = UUID().uuidString
        active = (index, id)
        if let clip = enclosingScrollView?.contentView {
            trackedClip = clip
            NotificationCenter.default.addObserver(self, selector: #selector(didScroll(_:)),
                                                   name: NSView.boundsDidChangeNotification, object: clip)
        }
        let card = MarkdownLinkCard(link: link, pinned: pinned, available: host.bounds.size, previews: previews, dismiss: { [weak self] in
            if self?.active?.id == id { self?.stopTrackingLink() }
        }, displayed: { [weak self] in
            if self?.active?.id == id { self?.previewed = id }
        })
        .id(id)
        .onDisappear { [weak self] in
            if self?.active?.id == id { self?.stopTrackingLink() }
        }
        .environment(\.openURL, openLink ?? OpenURLAction { _ in .discarded })
        menus.showHoverCard(id: id, anchorRect: anchor, prefersAbove: false, interactive: pinned, content: AnyView(card))
        needsDisplay = true
    }
}
#endif
