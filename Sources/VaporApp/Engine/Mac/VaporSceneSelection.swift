// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit

/// A read-only selection belongs to a particular presentation of one passage.
/// The editor keeps its independent native text input client and undo history.
@MainActor
final class VaporSceneSelection {
    private(set) weak var slot: VaporSceneLayer?
    private var anchor = 0
    private(set) var extending = false

    var value: String? {
        guard let slot, let range = slot.selectedRange, range.length > 0 else { return nil }
        return (slot.node.text as NSString).substring(with: range)
    }

    func clear() {
        slot?.select(nil)
        slot = nil
        anchor = 0
        extending = false
    }

    func begin(_ layer: VaporSceneLayer, at point: CGPoint, count: Int, shift: Bool) {
        guard let index = layer.position(at: point), let layout = layer.layout else { return clear() }
        extending = true
        if shift, slot === layer {
            extend(to: index)
            return
        }
        clear()
        slot = layer
        extending = true
        let range: NSRange
        if count >= 3 {
            range = (layer.node.text as NSString).paragraphRange(for: NSRange(location: index, length: 0))
        } else if count == 2 {
            range = layout.word(at: index)
        } else {
            range = NSRange(location: index, length: 0)
        }
        anchor = range.location
        layer.select(range)
    }

    func stop() { extending = false }

    func drag(to point: CGPoint) {
        guard extending, let index = slot?.position(at: point) else { return }
        extend(to: index)
    }

    private func extend(to end: Int) {
        let range = NSRange(location: min(anchor, end), length: abs(anchor - end))
        if range != slot?.selectedRange { slot?.select(range) }
    }

    func all() {
        guard let slot else { return }
        anchor = 0
        slot.select(NSRange(location: 0, length: slot.node.text.utf16.count))
    }

    /// Separate the explicit pasteboard write so tests can assert exact bytes
    /// and revocation without touching the person's system clipboard.
    @discardableResult
    func copy(_ write: (String) -> Void) -> Bool {
        guard let value else { return false }
        if let passage = slot?.node.passage, let range = slot?.selectedRange {
            write(passage.copy(range))
        } else {
            write(value)
        }
        return true
    }
}
