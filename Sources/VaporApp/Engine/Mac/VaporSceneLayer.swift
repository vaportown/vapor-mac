// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import QuartzCore
import SwiftUI
import VaporUI

/// Pure decoration stays below the text. The containing node owns the only
/// hit target, voice and ordering information for the control.
@MainActor
struct VaporSceneArtwork {
    let layer: CALayer
    var chipInset: CGFloat?
    var pulse: CALayer?
    var shimmer: CAGradientLayer?
    var sweep: CAGradientLayer?

    // spec[impl summary.pending.original] spec[impl ui.motion.reduced]
    // Move only a one-point underline. The words, selection, and link
    // geometry stay stationary and never require a display callback.
    static func summarizing(size: CGSize, ink: NSColor) -> Self {
        let (root, line) = band(size: size, height: 1, ink: ink.withAlphaComponent(0.38))
        return Self(layer: root, shimmer: line)
    }

    static let activityKey = "vapor.activity"

    // spec[impl session.grid.activity] spec[impl ui.motion.reduced]
    static func activity(size: CGSize, ink: NSColor) -> Self {
        let (root, line) = band(size: size, height: size.height,
                                ink: ink.withAlphaComponent(VaporMotion.activityOpacity))
        line.add(pass(for: line, width: size.width), forKey: activityKey)
        return Self(layer: root, sweep: line)
    }

    private static func band(size: CGSize, height: CGFloat, ink: NSColor) -> (CALayer, CAGradientLayer) {
        let line = CAGradientLayer()
        let width = size.width * VaporMotion.activityBand
        line.frame = CGRect(x: -width, y: size.height - height, width: width, height: height)
        line.colors = [NSColor.clear.cgColor, ink.cgColor, NSColor.clear.cgColor]
        line.startPoint = CGPoint(x: 0, y: 0.5)
        line.endPoint = CGPoint(x: 1, y: 0.5)
        let root = CALayer()
        root.frame = CGRect(origin: .zero, size: size)
        root.masksToBounds = true
        root.addSublayer(line)
        return (root, line)
    }

    private static func pass(for band: CALayer, width: CGFloat) -> CABasicAnimation {
        let pass = CABasicAnimation(keyPath: "position.x")
        pass.fromValue = -band.bounds.width / 2
        pass.toValue = width + band.bounds.width / 2
        pass.duration = VaporMotion.activityDuration
        pass.timingFunction = CAMediaTimingFunction(name: .linear)
        return pass
    }

    /// Mirror LaunchingMark on a compositor layer. Neither the icon nor its
    /// containing card needs a display callback while Rex is starting.
    func setReducedMotion(_ reduced: Bool) {
        if reduced { sweep?.removeAnimation(forKey: Self.activityKey) }
        if let shimmer {
            let key = "vapor.summarizing"
            if reduced {
                shimmer.removeAnimation(forKey: key)
            } else if shimmer.animation(forKey: key) == nil {
                let sweep = Self.pass(for: shimmer, width: layer.bounds.width)
                sweep.repeatCount = .infinity
                shimmer.add(sweep, forKey: key)
            }
        }
        guard let pulse else { return }
        let key = "vapor.launching"
        if reduced {
            pulse.removeAnimation(forKey: key)
        } else if pulse.animation(forKey: key) == nil {
            let glow = CABasicAnimation(keyPath: "opacity")
            glow.fromValue = 0
            glow.toValue = 1
            glow.duration = 0.7
            glow.autoreverses = true
            glow.repeatCount = .infinity
            glow.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            pulse.add(glow, forKey: key)
        }
    }
}

/// A clip can move through a paragraph without changing its line breaks.
/// Only visible lines have backing surfaces. Never clip a giant bitmap.
@MainActor
final class VaporSceneLayer {
    let clip = CALayer()
    private let face = CALayer()
    private(set) var lines = [Int: CATextLayer]()
    private(set) var layout: VaporSceneText?
    private(set) var selectedRange: NSRange?
    private var highlight: CAShapeLayer?
    private var linkFocus: CAShapeLayer?
    private(set) var artwork: VaporSceneArtwork?
    private(set) var node: VaporScene.Node
    private(set) var element: VaporSceneElement?
    private weak var reading: VaporSceneReading?
    private var showsFocus = false
    private var visibleArea = CGRect.null

    init(_ node: VaporScene.Node) {
        self.node = node
        clip.masksToBounds = true
        face.cornerCurve = .continuous
        face.masksToBounds = true
        clip.addSublayer(face)
    }

    func update(_ next: VaporScene.Node, visible: CGRect, host: VaporSceneView, reading: VaporSceneReading?,
                scale: CGFloat, force: Bool, focused: Bool) -> Bool {
        let theme = host.palette
        let previous = node.motion
        let moved = node.rect.origin != next.rect.origin || clip.frame.origin != visible.origin
        let changedText = node.passage !== next.passage || !node.text.utf8.elementsEqual(next.text.utf8)
        var changedArt = node.ornament != next.ornament
        if case .avatar(let id, _, _, _) = node.ornament, case .avatar(let newID, _, _, _) = next.ornament {
            changedArt = changedArt || !id.utf8.elementsEqual(newID.utf8)
        }
        let redraw = force || node.rect.size != next.rect.size || changedArt || node.selected != next.selected
            || (node.motion == .summarizing) != (next.motion == .summarizing)
        let repaint = redraw || node.style != next.style || node.role != next.role
            || node.enabled != next.enabled || showsFocus != focused || (focused && node.link != next.link)
        var reflow = force || node.style != next.style || node.role != next.role || node.rect.height != next.rect.height
            || node.maxLines != next.maxLines || changedText || changedArt
        // spec[impl session.grid.layout]
        // Opening the reader narrows many unchanged status and result lines.
        // Chips can change inset and wrapped titles still need new breaks.
        if !reflow, node.rect.width != next.rect.width {
            if node.maxLines == 1, node.role == nil, node.passage == nil,
               node.ornament == nil, layout?.centered == false {
                layout?.resizeCaption(to: next.rect.width, line: lines[0])
            } else {
                reflow = true
            }
        }
        let replaced = node.target != next.target || node.role != next.role || node.enabled != next.enabled || self.reading !== reading
        if (replaced || changedText) && host.selection.slot === self { host.selection.clear() }
        if replaced {
            element?.retire()
            element = nil
        }
        self.reading = reading
        let renew = element == nil || changedText || node.selected != next.selected
            || !node.label.utf8.elementsEqual(next.label.utf8) || node.identifier != next.identifier
            || showsFocus != focused
        showsFocus = focused
        node = next
        clip.frame = visible
        face.frame = node.rect.offsetBy(dx: -visible.minX, dy: -visible.minY)
        if redraw && artwork?.sweep == nil {
            artwork?.setReducedMotion(true)
            artwork?.layer.removeFromSuperlayer()
            if (node.id == VaporScene.Conversation.pendingStatus || node.motion == .summarizing),
               NSApp?.activationPolicy() != .prohibited {
                artwork = .summarizing(size: node.rect.size, ink: theme.ink)
            } else {
                artwork = node.ornament.flatMap { host.makeArtwork?($0, node.rect.size, scale, node.selected) }
            }
            if let artwork {
                face.insertSublayer(artwork.layer, at: 0)
                artwork.setReducedMotion(artwork.shimmer == nil ? host.reducedMotion : !host.allowsSessionMotion)
            }
        }
        if repaint { paintFace(theme: theme, focused: focused, scale: scale) }
        if reflow {
            for line in lines.values { line.removeFromSuperlayer() }
            lines.removeAll(keepingCapacity: true)
            layout = node.text.isEmpty || node.role == .editor ? nil :
                host.prepared(node) ?? VaporSceneText(node.text, style: node.style, width: node.rect.width,
                                                      limit: node.maxLines, appearance: theme,
                                                      chipInset: artwork?.chipInset, passage: node.passage)
        }
        let local = visible.offsetBy(dx: -node.rect.minX, dy: -node.rect.minY)
        // Whole tiles translate as a unit. Only a moving clip edge can
        // reveal an additional line or change the visible selection range.
        if reflow || visibleArea != local {
            visibleArea = local
            layout?.draw(in: face, clip: local, scale: scale, layers: &lines)
            if selectedRange != nil { paintSelection() }
        }
        if previous == .switching, node.motion != .switching || force || moved || replaced { stopSwitch() }
        // spec[impl session.switch.shown]
        // Fade only the explicit lookup label. A failure, a question or
        // the next report replaces it immediately.
        if node.motion == .switching, previous != .switching, changedText, node.enabled,
           !force, !moved, !replaced, host.allowsSessionMotion, host.visibleRect.intersects(visible) {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = VaporMotion.microDuration
            face.add(fade, forKey: "vapor.switch")
        }
        if (node.motion != nil && (node.style == .title || node.style == .menuTitle)) || artwork?.sweep != nil {
            // A different activity label can change the caption's width on
            // the same frame. Keep the running pass clipped to its new face.
            let allowed = !force && !changedText && !moved && host.allowsSessionMotion && host.visibleRect.intersects(visible)
            updateSweep(from: previous, allowed: allowed,
                        now: UInt64(max(0, Date().timeIntervalSince1970)), ink: theme.ink)
        }
        if renew, let role = node.role, role != .editor {
            let item = element ?? VaporSceneElement()
            item.update(node, in: host, focused: focused)
            item.setAccessibilityCustomActions(reading?.actions)
            if changedText, element != nil, role == .text, host.window != nil {
                NSAccessibility.post(element: item, notification: .valueChanged)
            }
            element = item
        }
        return reflow && layout != nil
    }

    func stopSwitch() {
        face.removeAnimation(forKey: "vapor.switch")
    }

    // spec[impl session.live.reply] spec[impl ui.motion.reduced]
    // Only the check and its verb receive the tint. The live activity
    // following them remains legible at its original contrast.
    func updateConfirmation(from prior: VaporScene.Motion?, to next: VaporScene.Motion?, allowed: Bool) {
        guard node.id == "reader.status" else { return }
        if allowed && prior == next && node.motion != .switching { return }
        stopConfirmation()
        let label = VaporScene.Reader.submittedLabel
        guard allowed, case .submitted = next, node.motion != .switching, selectedRange == nil,
              let first = lines[0], let text = first.string as? NSAttributedString,
              text.string.hasPrefix(label) else { return }
        let prefix = text.attributedSubstring(from: NSRange(location: 0, length: label.utf16.count))
        let fill = CALayer()
        fill.frame = first.frame
        fill.frame.size.width = min(first.frame.width, ceil(prefix.size().width))
        fill.backgroundColor = NSColor(VaporTheme.ok).cgColor
        fill.cornerRadius = 4
        fill.opacity = 0
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = VaporMotion.confirmationOpacity
        fade.toValue = 0
        fade.duration = VaporMotion.confirmationDuration
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        fill.add(fade, forKey: "vapor.submitted")
        face.insertSublayer(fill, at: 0)
        artwork = VaporSceneArtwork(layer: fill)
    }

    func stopConfirmation() {
        guard node.id == "reader.status", let artwork else { return }
        artwork.layer.removeAnimation(forKey: "vapor.submitted")
        artwork.layer.removeFromSuperlayer()
        self.artwork = nil
    }

    // The source is the previous accepted frame. Selection, mount, resize,
    // restoration and replacement each establish a fresh baseline.
    func updateSweep(from previous: VaporScene.Motion?, allowed: Bool, now: UInt64, ink: NSColor) {
        func stop() {
            guard artwork?.sweep != nil else { return }
            artwork?.setReducedMotion(true)
            artwork?.layer.removeFromSuperlayer()
            artwork = nil
        }
        guard allowed, node.enabled, node.style == .title || node.style == .menuTitle,
              case let .activity(before, oldEpoch) = previous,
              case let .activity(next, epoch) = node.motion, oldEpoch == epoch else { return stop() }
        let playing = artwork?.sweep?.animation(forKey: VaporSceneArtwork.activityKey) != nil
        if playing && next.canContinue(previous: before, now: now) { return }
        stop()
        guard next.shouldPlay(previous: before, now: now, playing: playing) else { return }
        // A single line can sit in a two-line slot. Keep the band within
        // the laid-out label, even in a wide list with a short title.
        var box = CGRect.null
        for line in lines.values {
            guard let text = line.string as? NSAttributedString else { continue }
            var frame = line.frame
            frame.size.width = min(frame.width, ceil(text.size().width))
            box = box.union(frame)
        }
        box = box.intersection(face.bounds)
        guard !box.isEmpty else { return }
        let nextArt = VaporSceneArtwork.activity(size: box.size, ink: ink)
        nextArt.layer.frame = box
        face.insertSublayer(nextArt.layer, at: 0)
        artwork = nextArt
    }

    private func paintFace(theme: VaporSceneAppearance, focused: Bool, scale: CGFloat) {
        let fill: NSColor
        switch node.style {
        case .background, .panel: fill = theme.paper
        case .card, .button: fill = theme.card
        case .selectedCard: fill = theme.selection
        case .requestBubble: fill = theme.accent.withAlphaComponent(0.12)
        case .editor: fill = theme.field
        case .primaryButton: fill = theme.accent
        case .separator: fill = theme.ink.withAlphaComponent(0.12)
        default: fill = .clear
        }
        let control = node.role == .button || node.style == .editor
        let rounded = control || node.style == .requestBubble || node.style == .selectedCard || node.style == .card
        face.backgroundColor = artwork == nil ? fill.cgColor : nil
        face.cornerRadius = rounded ? 8 : 0
        face.borderWidth = focused && node.link == nil
            ? (node.style == .editor ? 1 : 2) : (control && artwork == nil ? 1 / scale : 0)
        face.borderColor = (focused ? theme.accent : theme.ink.withAlphaComponent(0.16)).cgColor
        face.opacity = node.enabled ? 1 : 0.52
        if focused, let link = node.link {
            // The union of a wrapped caption includes unrelated prose.
            let path = CGMutablePath()
            for piece in link.fragments {
                path.addRect(piece.offsetBy(dx: -node.rect.minX, dy: -node.rect.minY))
            }
            let mark = linkFocus ?? CAShapeLayer()
            mark.frame = face.bounds
            mark.path = path
            mark.fillColor = theme.accent.withAlphaComponent(0.16).cgColor
            if linkFocus == nil { face.addSublayer(mark); linkFocus = mark }
        } else if let linkFocus {
            linkFocus.removeFromSuperlayer()
            self.linkFocus = nil
        }
    }

    func position(at point: CGPoint) -> Int? {
        guard let layout, let line = lines.values.first, node.role == .text else { return nil }
        let y = max(clip.frame.minY, min(clip.frame.maxY - 0.001, point.y))
        let local = CGPoint(x: point.x - node.rect.minX, y: y - node.rect.minY)
        return layout.position(at: local, height: node.rect.height, scale: line.contentsScale)
    }

    func select(_ range: NSRange?) {
        guard node.role == .text, range != selectedRange else { return }
        let value = node.text as NSString
        if let range, range.length < 0 || range.length > value.length || range.location < 0 ||
            range.location > value.length - range.length { return select(nil) }
        let selected = range.flatMap { $0.length == 0 ? nil : value.substring(with: $0) }
        selectedRange = range
        if range != nil { stopConfirmation() }
        element?.setAccessibilitySelectedTextRange(range ?? NSRange(location: 0, length: 0))
        element?.setAccessibilitySelectedText(selected)
        if let element { NSAccessibility.post(element: element, notification: .selectedTextChanged) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        paintSelection()
        CATransaction.commit()
    }

    private func paintSelection() {
        guard let layout, let selectedRange, selectedRange.length > 0 else {
            highlight?.removeFromSuperlayer()
            highlight = nil
            return
        }
        let mark = highlight ?? CAShapeLayer()
        let local = clip.frame.offsetBy(dx: -node.rect.minX, dy: -node.rect.minY)
        mark.frame = local
        mark.fillColor = NSColor.selectedTextBackgroundColor.cgColor
        mark.path = layout.highlight(selectedRange, visible: lines, clip: local)
        if highlight == nil {
            face.insertSublayer(mark, at: 0)
            highlight = mark
        }
    }

    func retire() {
        if node.motion == .switching { stopSwitch() }
        stopConfirmation()
        artwork?.setReducedMotion(true)
        select(nil)
        element?.retire()
        element = nil
        clip.removeFromSuperlayer()
    }
}

/// Retaining an old accessibility object must not grant a second press
/// on a new connection which happens to display a card with the same ID.
@MainActor
final class VaporSceneElement: NSAccessibilityElement {
    // AppKit's Objective-C overrides do not carry main actor annotations.
    // Cross that boundary with an isolated address, never the native object.
    @MainActor
    private final class Address {
        weak var owner: VaporSceneView?
        weak var element: VaporSceneElement?
        var id: VaporScene.ID?
        var target: VaporScene.Target?
        nonisolated init() {}
    }

    nonisolated private let address = Address()

    func update(_ node: VaporScene.Node, in host: VaporSceneView, focused: Bool) {
        address.owner = host
        address.element = self
        address.id = node.id
        address.target = node.target
        setAccessibilityElement(true)
        setAccessibilityParent(host)
        setAccessibilityIdentifier(node.identifier)
        setAccessibilityRole(node.role == .text ? .staticText : (node.role == .link ? .link : .button))
        if node.role == .link { setAccessibilityHelp("Review the full address before opening") }
        if node.target?.intent == .action("steer") {
            setAccessibilityHelp("Send this instruction to the running turn.")
        } else if node.target?.intent == .send {
            setAccessibilityHelp(node.label == "Queue" ? "Return queues a reply for the next turn." : "Return sends your reply.")
        }
        setAccessibilityLabel(node.label.isEmpty ? node.text : node.label)
        setAccessibilityValue(node.role == .text ? node.text : nil)
        if node.role == .text { setAccessibilityNumberOfCharacters(node.text.utf16.count) }
        setAccessibilityEnabled(node.enabled)
        setAccessibilitySelected(node.selected)
        setAccessibilityFocused(focused)
    }

    func retire() {
        address.owner = nil
        address.element = nil
        address.id = nil
        address.target = nil
        setAccessibilityEnabled(false)
        setAccessibilityFocused(false)
        setAccessibilitySelected(false)
        setAccessibilityLabel(nil)
        setAccessibilityHelp(nil)
        setAccessibilityValue(nil)
        setAccessibilityNumberOfCharacters(0)
        setAccessibilitySelectedText(nil)
        setAccessibilitySelectedTextRange(NSRange(location: 0, length: 0))
        setAccessibilityIdentifier(nil)
        setAccessibilityElement(false)
        setAccessibilityCustomActions(nil)
        setAccessibilityParent(nil)
    }

    override func accessibilityFrame() -> NSRect {
        guard Thread.isMainThread else { return .zero }
        return MainActor.assumeIsolated { [address] in
            guard let owner = address.owner, let window = owner.window, let id = address.id,
                  let element = address.element, let layer = owner.slots[id], layer.element === element else { return .zero }
            return window.convertToScreen(owner.convert(layer.clip.frame, to: nil))
        }
    }

    override func accessibilityPerformPress() -> Bool {
        guard Thread.isMainThread else { return false }
        return MainActor.assumeIsolated { [address] in
            guard let owner = address.owner, let id = address.id,
                  let target = address.target, let element = address.element else { return false }
            return owner.press(element, id: id, target: target)
        }
    }
}

/// Both the containing group and readable text expose the same paging actions.
/// An old rotor entry cannot keep a disappeared conversation or view alive.
@MainActor
final class VaporSceneReading {
    private weak var owner: VaporSceneView?
    let target: VaporScene.Target

    init(owner: VaporSceneView, target: VaporScene.Target) {
        self.owner = owner
        self.target = target
    }

    lazy var actions = [
        page("Scroll conversation up", -1),
        page("Scroll conversation down", 1)
    ]

    private func page(_ name: String, _ direction: CGFloat) -> NSAccessibilityCustomAction {
        NSAccessibilityCustomAction(name: name) { [weak self] in
            guard Thread.isMainThread else { return false }
            return MainActor.assumeIsolated {
                guard let self, let owner = self.owner else { return false }
                return owner.page(self, direction: direction)
            }
        }
    }
}
