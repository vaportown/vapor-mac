// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CoreGraphics
import Foundation
import VaporMacCore

/// The simulation publishes a complete frame in logical points, with a
/// top-left origin. Drawing and interaction consume the same snapshot.
enum VaporScene {
    typealias ID = String

    enum Intent: Equatable, Hashable, Sendable {
        case select(String)
        case close
        case inspect
        case edit
        case send
        case action(String)
    }

    /// Stays stable during scrolling and cosmetic updates. A replacement
    /// connection, permission, destination or editing offer changes the epoch.
    struct Target: Equatable, Hashable, Sendable {
        let id: ID
        let epoch: UInt64
        let intent: Intent
        var edit: UInt64 = 0
        var session: String?
    }

    enum Key: Equatable, Sendable {
        case up, down, left, right, home, end, pageUp, pageDown, enter, escape, tab, backTab
    }

    enum Input: Equatable, Sendable {
        case activate(Target)
        case context(Target, CGPoint)
        case focus(Target)
        case scroll(CGPoint, CGFloat)  // positive moves further down the document
        case key(Key)
        case draft(Target, String, NSRange)
        case submit(Target)           // from the active editor
    }

    enum Style: Hashable, Sendable {
        case background, card, selectedCard, separator, panel, requestBubble
        case title, status, muted, label, context, body, request, heading
        case menuTitle, menuStatus, menuMeta, menuTool
        case editor, button, primaryButton
    }

    enum Role: Equatable, Sendable {
        case button, text, editor, link
    }

    enum Ornament: Equatable, Sendable {
        case avatar(id: String, status: String, topic: Int?, slot: Int?)
        case mark(String)
        case chip(Int?)
        case provider(String)
        case card(status: String, topic: Int?, slot: Int?)
    }

    // Keep the sample off the hot path for ordinary text and control nodes.
    // A change to motion alone never changes the text layout or the target.
    enum Motion: Equatable, Sendable {
        case summarizing
        case switching
        indirect case submitted(UInt64)
        indirect case activity(ActivitySweepState, epoch: UInt64)
    }

    struct Node: Equatable, Sendable, Identifiable {
        let id: ID
        var rect: CGRect
        var clip: CGRect
        var style: Style
        var text: String = ""
        var maxLines: Int = 1
        var role: Role?
        var label: String = ""
        var identifier: String = ""
        var target: Target?
        var selected: Bool = false
        var enabled: Bool = true
        var ornament: Ornament?
        var motion: Motion?
        var passage: Passage?
        var link: WebTarget?

        var visibleRect: CGRect { rect.intersection(clip) }

        func contains(_ point: CGPoint) -> Bool {
            guard visibleRect.contains(point) else { return false }
            return role != .link || link?.fragments.contains(where: { $0.contains(point) }) == true
        }

        // The native input adapter addresses selections in UTF-16. Equivalent
        // Unicode spellings can have different lengths and selection offsets.
        func displays(_ value: Node) -> Bool {
            guard self == value, text.utf8.elementsEqual(value.text.utf8),
                  label.utf8.elementsEqual(value.label.utf8) else { return false }
            if case .avatar(let id, _, _, _) = ornament,
               case .avatar(let next, _, _, _) = value.ornament {
                return id.utf8.elementsEqual(next.utf8)
            }
            return true
        }
    }

    // spec[impl session.grid.scale]
    /// Every surface compares against the last published image, including
    /// exact UTF-8 content, ordering and removed controls. Skipped offers
    /// never advance the revision or replace the baseline used for input.
    struct FrameBuilder {
        private(set) var last: Frame?
        // Keep one copy of the drawn nodes for paint and input.
        private var offsets: [ID: Int] = [:]

        subscript(_ id: ID) -> Node? {
            guard let index = offsets[id] else { return nil }
            return last?.nodes[index]
        }

        mutating func publish(_ next: [Node], size: CGSize, focus: ID? = nil,
                              selection: NSRange? = nil, repaint: Bool = false) -> Frame? {
            var drawn = [ID: Int](minimumCapacity: next.count)
            var changed: Set<ID> = []
            for i in next.indices {
                let node = next[i]
                drawn[node.id] = i
                if repaint || self[node.id]?.displays(node) != true { changed.insert(node.id) }
            }
            let removed = Set(offsets.keys.filter { drawn[$0] == nil })
            let focused: ID? = focus.flatMap { id in
                guard let index = drawn[id], next[index].target != nil else { return nil }
                return id
            }
            guard !changed.isEmpty || !removed.isEmpty || last?.size != size ||
                last?.focus != focused || last?.selection != selection ||
                last?.nodes.elementsEqual(next, by: { $0.id == $1.id }) != true else { return nil }
            let frame = Frame(revision: (last?.revision ?? 0) &+ 1, size: size, nodes: next, changed: changed,
                              removed: removed, focus: focused, selection: selection, caret: nil)
            last = frame
            offsets = drawn
            return frame
        }
    }

    struct Frame: Equatable, Sendable {
        let revision: UInt64
        let size: CGSize
        let nodes: [Node]              // back to front
        let changed: Set<ID>           // relative to revision - 1
        let removed: Set<ID>
        let focus: ID?
        let selection: NSRange?
        let caret: CGRect?

        /// Disabled controls consume hits. Never send a click through to a
        /// different target behind a disabled button or the reader.
        func hit(_ point: CGPoint) -> Target? {
            for node in nodes.reversed() where node.contains(point) {
                if node.style == .panel { return nil }
                if node.role == .button || node.role == .editor || node.role == .link {
                    return node.enabled ? node.target : nil
                }
            }
            return nil
        }
    }
}
