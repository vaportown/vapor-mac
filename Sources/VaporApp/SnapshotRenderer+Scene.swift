// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

extension SnapshotRenderer {
    // spec[verify session.grid.identity] spec[verify session.live.freshness]
    // spec[verify session.grid.cell-content+3] spec[verify session.grid.layout]
    static func renderSessionScenes(to folder: URL) throws -> [String] {
        let names = ["scene-sessions", "scene-reply", "scene-review", "scene-live", "scene-withdrawn",
                     "scene-reopened", "scene-submitted", "scene-review-compact"]
        let files = names.map { folder.appendingPathComponent($0 + ".png") }
        try renderSessionScenes(files: files, size: CGSize(width: 1210, height: 790), reviewOnly: false)
        try renderSessionScenes(files: files, size: CGSize(width: 390, height: 780), reviewOnly: true)
        return files.map(\.path)
    }

    private static func renderSessionScenes(files: [URL], size: CGSize, reviewOnly: Bool) throws {
        let fixture = try SceneFixture(count: 120)
        defer { fixture.close() }
        try fixture.reply(0, withProof: true)
        var owner: MainWindowModel?
        var menus: VaporOverlayCoordinator?
        var opened: [URL] = []
        let view = fixture.window { model, overlays in
            menus = overlays
            owner = model
            model.density = .standard
            model.request(.list(clearSelection: true), store: fixture.store)
        }
        .environment(\.openURL, OpenURLAction { url in
            opened.append(url)
            return .handled
        })
        .environment(\.sessionSceneSnapshot, fixture)
        .environment(\.accessibilityEnabled, true)
        .transaction { $0.disablesAnimations = true }
        .preferredColorScheme(snapshotAppearance == .aqua ? .light : .dark)

        try renderPNG(view: view, to: files[reviewOnly ? 7 : 6], size: size) { root in
            guard let window = root.window, !window.isVisible, let model = owner else {
                throw failure("Expected an offscreen session window.")
            }
            @MainActor func wait(_ label: String, for check: ([VaporSceneView]) -> Bool) throws {
                let deadline = ContinuousClock.now + .seconds(6)
                repeat {
                    guard !window.isVisible else { throw failure("A scene checkpoint became visible.") }
                    root.layoutSubtreeIfNeeded()
                    let surfaces = flushScenes(in: root)
                    if check(surfaces) { return }
                    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                } while ContinuousClock.now < deadline
                throw failure("No scene checkpoint for " + label)
            }
            let id = VaporScene.Card.key(fixture.selected)
            @MainActor func open(after withdrawn: UInt64? = nil) throws {
                var card: VaporSceneElement?
                try wait(withdrawn == nil ? "the pinned proof" : "the restored proof on a fresh card") { surfaces in
                    let cells = surfaces.flatMap { $0.slots.values }.filter { $0.node.identifier.hasPrefix("vapor.grid.cell.") }
                    guard !cells.isEmpty, cells.count < 120, let slot = surfaces.compactMap({ $0.slots[id] }).first,
                          let target = slot.node.target else { return false }
                    // A visible card can still belong to the previous permission.
                    // Wait for its replacement before attempting the one press.
                    if let withdrawn, target.epoch == withdrawn || !slot.node.label.contains(fixture.latest) {
                        return false
                    }
                    card = slot.element
                    return card != nil
                }
                guard card?.accessibilityPerformPress() == true else { throw failure("No visible session to open.") }
                guard model.selection == fixture.selected, model.panelSelection == fixture.selected else {
                    throw failure("The pinned card did not open its session.")
                }
            }
            @MainActor func reader() throws -> VaporSceneView {
                var mounted: VaporSceneView?
                try wait("the current reply and its editing offer") { surfaces in
                    mounted = surfaces.first {
                        $0.editor != nil && $0.slots["response"]?.node.text == fixture.latest
                    }
                    return mounted != nil && model.panelSelection == fixture.selected
                }
                guard let mounted else { throw failure("The reader closed.") }
                return mounted
            }
            @MainActor func type(_ text: String, in scene: VaporSceneView,
                                 correction: String? = nil) throws -> VaporSceneElement {
                guard let field = scene.editor?.textView, window.makeFirstResponder(field) else {
                    throw failure("The session editor could not accept focus.")
                }
                field.insertText(text, replacementRange: NSRange(location: 0, length: field.string.utf16.count))
                try wait(correction == nil ? "the corrected reply" : "the line break notice") { _ in
                    field.string == text && scene.slots["composer.editor"]?.node.text == text &&
                        scene.slots["composer.note"]?.node.text == correction &&
                        scene.slots["composer.send"]?.node.enabled == (correction == nil)
                }
                guard let send = scene.slots["composer.send"]?.element else { throw failure("Missing Reply.") }
                return send
            }

            try wait("the session grid") { $0.contains { $0.slots[id] != nil } }
            if !reviewOnly { try writePNG(root, to: files[0], size: size) }
            try open()
            let first = try reader()
            guard let field = first.editor?.textView, let request = first.slots["prompt"]?.node,
                  let answer = first.slots["response"]?.node, request.rect.minX > answer.rect.minX,
                  let speaker = first.slots["speaker"]?.node, speaker.text.contains("Summary"),
                  let chapter = first.slots["chapter"]?.node, chapter.style == .context,
                  chapter.text == "We checked the bird index against the printer’s proof.",
                  chapter.passage?.runs.contains(where: { $0.strong }) == true,
                  first.slots.values.filter({ $0.node.text == answer.text }).count == 1,
                  chapter.rect.maxY < speaker.rect.minY, speaker.rect.maxY < answer.rect.minY,
                  first.slots["turn"] == nil,
                  first.slots["reader.inspect"] != nil,
                  let box = first.slots["composer.editor"]?.node.rect,
                  let sendBox = first.slots["composer.send"]?.node.rect,
                  box.contains(sendBox), VaporScene.ReplyLayout.textBox(box).maxY < sendBox.minY else {
                throw failure("The reader lost its speaker, reading order or integrated reply controls.")
            }
            if !reviewOnly { try writePNG(root, to: files[1], size: size) }
            // spec[verify markdown.link.target-shown] spec[verify markdown.link.person-opens]
            guard let menus, let link = first.slots.values.first(where: { $0.node.role == .link }),
                  link.node.label == "printer’s proof", let action = link.element,
                  action.accessibilityPerformPress() else { throw failure("Expected a selectable print proof.") }
            try wait("review without opening the proof") { _ in menus.hoverCard?.interactive == true }
            _ = try element(in: root, id: "vapor.markdown.open", enabled: true, timeout: .seconds(6))
            _ = try element(in: root, id: "vapor.markdown.dismiss", enabled: true)
            _ = try element(in: root, text: "https://press.invalid/guide/cover#trim")
            guard opened.isEmpty else { throw failure("Review opened a destination.") }
            if reviewOnly { return }
            try writePNG(root, to: files[2], size: size)

            // Revoke a caption without changing the chapter range or turn.
            try fixture.reply(0)
            try wait("the withdrawn proof") { _ in
                menus.hoverCard == nil && first.slots.values.allSatisfy { $0.node.role != .link }
            }
            guard !action.accessibilityPerformPress(), opened.isEmpty else {
                throw failure("The earlier print proof still had a live link.")
            }
            let reads = fixture.reads
            let draft = "Leave the heron where it is.\nSend a proof before printing."
            let unavailable = try type(draft, in: first, correction: "Keep the reply on one line.")
            guard !unavailable.accessibilityPerformPress(), fixture.submissions.isEmpty else {
                throw failure("An uncorrected draft accepted a press.")
            }
            let selection = (draft as NSString).range(of: "heron")
            field.setSelectedRange(selection)
            try fixture.reply(1)
            let revised = try reader()
            guard revised === first, revised.editor?.textView === field, field.string == draft,
                  field.selectedRange() == selection, fixture.reads == reads,
                  let correction = revised.slots["composer.note"]?.node.rect,
                  let enclosing = revised.slots["composer.editor"]?.node.rect,
                  correction.minY > enclosing.maxY,
                  revised.slots["composer.send"]?.node.enabled == false,
                  window.firstResponder === field else {
                throw failure("A live update replaced the editor, draft or selection.")
            }
            try writePNG(root, to: files[3], size: size)
            let corrected = "Leave the heron where it is. Send a proof before printing."
            let stale = try type(corrected, in: first)
            guard !unavailable.accessibilityPerformPress(), fixture.submissions.isEmpty else {
                throw failure("A disabled button acquired the next edit.")
            }
            fixture.withdraw()
            // Exercise a queued press before the display link has observed
            // the withdrawal, then the retained element after retirement.
            _ = stale.accessibilityPerformPress()
            try wait("withdrawn input") { _ in first.editor == nil && !field.isEditable && field.string.isEmpty }
            guard !stale.accessibilityPerformPress(), fixture.submissions.isEmpty else {
                throw failure("Withdrawn input still accepted a reply.")
            }
            _ = try element(in: root, id: "vapor.panel")
            try writePNG(root, to: files[4], size: size)

            model.request(.list(clearSelection: true), store: fixture.store)
            var withdrawn: UInt64?
            try wait("the closed panel and deselected card") { surfaces in
                guard model.panelSelection == nil, model.selection == nil,
                      surfaces.allSatisfy({ $0.slots["reader"] == nil }),
                      let slot = surfaces.compactMap({ $0.slots[id] }).first, !slot.node.selected else { return false }
                withdrawn = slot.node.target?.epoch
                return withdrawn != nil
            }
            guard let withdrawn else { throw failure("Missing the withdrawn card.") }
            fixture.restore()
            try fixture.reply(2)
            try open(after: withdrawn)
            let second = try reader()
            guard second !== first, second.editor?.textView !== field, !stale.accessibilityPerformPress(),
                  fixture.submissions.isEmpty else { throw failure("An earlier editor survived the new offer.") }
            let reply = "Send the proof to the printer."
            let current = try type(reply, in: second)
            try writePNG(root, to: files[5], size: size)
            guard current.accessibilityPerformPress() else { throw failure("Reply did not reach the new offer.") }
            _ = current.accessibilityPerformPress()
            try wait("exactly one submitted reply") { _ in
                fixture.submissions == [reply] && second.slots["outgoing"]?.node.text == reply
            }
        }
    }
}
#endif
