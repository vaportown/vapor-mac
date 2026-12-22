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
        let wide = try renderSessionScenes(in: folder, size: CGSize(width: 1210, height: 790), reviewOnly: false)
        let narrow = try renderSessionScenes(in: folder, size: CGSize(width: 390, height: 780), reviewOnly: true)
        let compact = try renderSteer(in: folder, width: 320)
        let regular = try renderSteer(in: folder, width: 560)
        return wide + narrow + compact + regular
    }

    // spec[verify session.live.steer] spec[verify session.live.revocation]
    private static func renderSteer(in folder: URL, width: Int) throws -> [String] {
        let fixture = try SceneFixture(count: 1, steerTurn: String(repeating: "c", count: 32))
        defer { fixture.close() }
        let store = fixture.store
        let model = MainWindowModel(defaults: nil)
        model.select(fixture.selected, store: store)
        try fixture.reply(0)
        let panel = SessionScenePanel(task: fixture.task, store: store, model: model)
            .environment(\.sessionSceneSnapshot, fixture)
            .environment(\.accessibilityEnabled, true)
            .environment(\.scenePhase, .background)
            .transaction { $0.disablesAnimations = true }
            .preferredColorScheme(snapshotAppearance == .aqua ? .light : .dark)
        let size = CGSize(width: width, height: 620)
        let offered = folder.appendingPathComponent("scene-steer-\(width).png")
        let sent = folder.appendingPathComponent("scene-steered-\(width).png")
        try renderPNG(view: panel, to: sent, size: size) { root in
            guard let window = root.window, let mount = store.inputMount(fixture.task) else {
                throw failure("No synthetic session input.")
            }
            let editor = store.sessionInputs.editor(mount)
            @MainActor func wait(_ label: String, for check: (VaporSceneView) -> Bool) throws -> VaporSceneView {
                let deadline = ContinuousClock.now + .seconds(6)
                repeat {
                    guard !window.isVisible, !window.isKeyWindow else { throw failure("Expected a hidden reader.") }
                    root.layoutSubtreeIfNeeded()
                    if let reader = flushScenes(in: root).first(where: { $0.slots["response"]?.node.text == fixture.latest }),
                       check(reader) { return reader }
                    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                } while ContinuousClock.now < deadline
                throw failure("Missing " + label + " in the \(width)-point reader.")
            }
            let scene = try wait("the active turn") { $0.editor != nil && $0.slots["composer.steer"] != nil }
            let text = "Keep the heron in place."
            guard let field = scene.editor?.textView, window.makeFirstResponder(field) else {
                throw failure("The working session lost focus.")
            }
            field.insertText(text, replacementRange: NSRange(location: 0, length: 0))
            _ = try wait("the first Steer offer") { $0 === scene && $0.slots["composer.steer"]?.node.enabled == true }
            guard let stale = scene.slots["composer.steer"]?.element, editor.draft == text else {
                throw failure("Missing the original steering choice.")
            }
            // The shared editor can refresh on another surface while Chat is open.
            fixture.steerTurn = String(repeating: "d", count: 32)
            let change = Task { await editor.read { model.panelSelection == fixture.selected } }
            defer { change.cancel() }
            _ = try wait("the replacement turn") {
                $0 === scene && editor.steerIntent?.steerTurn == fixture.steerTurn &&
                    $0.slots["composer.steer"]?.element !== stale && $0.slots["composer.steer"]?.node.enabled == true
            }
            guard !stale.accessibilityPerformPress(), fixture.attempts == 0,
                  let current = scene.slots["composer.steer"]?.element, scene.editor?.textView.string == text,
                  scene.slots["composer.send"]?.node.label == "Queue", scene.slots["composer.send"]?.node.enabled == true,
                  scene.slots["speaker"]?.node.text.contains("Summary") == true else {
                throw failure("A retired turn could steer or the draft, summary or Queue disappeared.")
            }
            try writePNG(root, to: offered, size: size)
            guard current.accessibilityPerformPress() else { throw failure("The current turn could not be steered.") }
            _ = current.accessibilityPerformPress()
            _ = try wait("one confirmed instruction") {
                $0 === scene && editor.draft.isEmpty && $0.slots["outgoing"]?.node.text == text &&
                    $0.editor?.textView.string == "" && fixture.submissions == [text]
            }
            guard fixture.attempts == 1, !current.accessibilityPerformPress() else {
                throw failure("Steer did not retire after one send.")
            }
        }
        return [offered.path, sent.path]
    }

    private static func renderSessionScenes(in folder: URL, size: CGSize, reviewOnly: Bool) throws -> [String] {
        let fixture = try SceneFixture(count: 120, includeReplyExcerpts: !reviewOnly)
        defer { fixture.close() }
        if reviewOnly { try fixture.reply(0, withProof: true) } else { fixture.withholdSummary() }
        var owner: MainWindowModel?
        var menus: VaporOverlayCoordinator?
        var opened: [URL] = []
        let view = fixture.window { model, overlays in
            menus = overlays
            owner = model
            model.density = .standard
            model.observeReaderMount = { driver, id in
                driver.bindings.earlierActive = { !reviewOnly && id == fixture.selected }
                driver.bindings.readEarlier = { request in try fixture.readEarlier(request) }
                driver.bindings.originalActive = { !reviewOnly && id == fixture.selected }
                driver.bindings.readOriginal = { request, _ in try fixture.readOriginal(request) }
            }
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

        let last = folder.appendingPathComponent(reviewOnly ? "scene-review-compact.png" : "scene-submitted.png")
        var paths = [String]()
        try renderPNG(view: view, to: last, size: size) { root in
            guard let window = root.window, !window.isVisible, let model = owner else {
                throw failure("Expected an offscreen session window.")
            }
            @MainActor func capture(_ name: String) throws {
                let file = folder.appendingPathComponent(name + ".png")
                try writePNG(root, to: file, size: size)
                paths.append(file.path)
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
            if !reviewOnly { try capture("scene-sessions") }
            try open()
            var original: VaporSceneView?
            var originalField: NSTextView?
            let earlyDraft = "Check the cover before printing."
            let earlySelection = (earlyDraft as NSString).range(of: "cover")
            if !reviewOnly {
                // A successful empty read is different from a host still loading.
                // Keep the authored result usable until the private summary arrives.
                try wait("the original result without a chapter") { surfaces in
                    original = surfaces.first {
                        $0.editor != nil && $0.slots["reader.summaries"] != nil &&
                            $0.slots["response"]?.node.text == "The cover needs another 2 mm of bleed."
                    }
                    return fixture.emptyReads > 0 && original != nil
                }
                guard let original, let field = original.editor?.textView,
                      original.slots["chapter.title"] == nil, original.slots["chapter"] == nil,
                      original.slots["pending.status"] == nil, original.slots["reader.inspect"] != nil,
                      original.slots["speaker"]?.node.text.contains("Last result") == true else {
                    throw failure("The reader attributed a result to an absent summary.")
                }
                originalField = field
                _ = try type(earlyDraft, in: original)
                field.setSelectedRange(earlySelection)
                try capture("scene-missing")
                fixture.showFallback()
                try wait("the excerpt in place of the first summary") { _ in
                    original.slots["response"]?.node.text == "Excerpt · The cover needs another 2 mm of bleed."
                }
                guard original.slots["reader.summaries"] != nil,
                      original.slots["speaker"]?.node.text.contains("Latest turn 1") == true,
                      original.slots["chapter.title"] == nil, original.slots["chapter"] == nil,
                      original.slots["pending.status"] == nil,
                      original.editor?.textView === field, window.firstResponder === field,
                      field.string == earlyDraft, field.selectedRange() == earlySelection, fixture.submissions.isEmpty else {
                    throw failure("The excerpt took over the chapter, lost recovery or interrupted typing.")
                }
                try capture("scene-excerpt")
                try fixture.reply(0, withProof: true)
            }
            let first = try reader()
            guard let field = first.editor?.textView, let request = first.slots["prompt"]?.node,
                  let answer = first.slots["response"]?.node, request.rect.minX > answer.rect.minX,
                  let speaker = first.slots["speaker"]?.node, speaker.text.contains("Summary"),
                  first.slots["reader.summaries"] == nil,
                  let title = first.slots["chapter.title"]?.node, title.text == "Field guide proof",
                  let chapter = first.slots["chapter"]?.node, chapter.style == .context,
                  chapter.text == "We checked the bird index against the printer’s proof.",
                  chapter.passage?.runs.contains(where: { $0.strong }) == true,
                  first.slots.values.filter({ $0.node.text == answer.text }).count == 1,
                  request.rect.maxY < title.rect.minY, title.rect.maxY < chapter.rect.minY,
                  chapter.rect.maxY < speaker.rect.minY, speaker.rect.maxY < answer.rect.minY,
                  first.slots["turn"] == nil,
                  first.slots["reader.inspect"] != nil,
                  let box = first.slots["composer.editor"]?.node.rect,
                  let sendBox = first.slots["composer.send"]?.node.rect,
                  box.contains(sendBox), VaporScene.ReplyLayout.textBox(box).maxY < sendBox.minY else {
                throw failure("The reader lost its speaker, reading order or integrated reply controls.")
            }
            if !reviewOnly {
                guard first === original, field === originalField, field.string == earlyDraft,
                      field.selectedRange() == earlySelection, window.firstResponder === field,
                      fixture.submissions.isEmpty else {
                    throw failure("Receiving the first chapter disturbed a reply in progress.")
                }
                try capture("scene-reply")
            }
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
            try capture("scene-review")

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

            // spec[verify session.timeline.chapter-reader]
            // A long original can push the verified chapter outside the clip.
            // Press the mounted controls while the two-line reply has focus.
            let report = (1...40).map { "Plate \($0). The sky reaches the bleed." }.joined(separator: "\n")
            @MainActor func visible(_ id: String) -> Bool {
                guard let slot = first.slots[id], slot.clip.superlayer != nil, !slot.clip.isHidden,
                      !first.isHiddenOrHasHiddenAncestor, !slot.node.rect.isEmpty,
                      slot.node.visibleRect == slot.node.rect else { return false }
                let painted = slot.clip.frame.intersection(first.visibleRect)
                return painted.contains(slot.node.rect.insetBy(dx: 0.5, dy: 0.5))
            }
            @MainActor func editing() -> Bool {
                first.editor?.textView === field && window.firstResponder === field &&
                    field.string == draft && field.selectedRange() == selection &&
                    first.slots["composer.editor"]?.node.text == draft && visible("composer.editor") &&
                    first.slots["composer.send"]?.node.enabled == false && fixture.submissions.isEmpty
            }
            @MainActor func atLatest() -> Bool {
                guard let tail = first.slots["pending.response"], tail.node.text == report,
                      tail.lines.values.contains(where: { line in
                          guard line.superlayer != nil, !line.isHidden,
                                let text = line.string as? NSAttributedString else { return false }
                          return text.string.contains("Plate 40.")
                      }) else { return false }
                let shown = tail.clip.frame.intersection(first.visibleRect)
                return !shown.isEmpty && shown.minY > tail.node.rect.minY &&
                    abs(shown.maxY - tail.node.rect.maxY) < 0.5 && first.slots["chapter"] == nil &&
                    first.slots["reader.toLatest"] == nil && visible("reader.toSummary") && visible("reader.inspect")
            }
            try fixture.reply(0, pending: report)
            try wait("the last plate below the completed chapter") { _ in atLatest() }
            guard editing(), first.slots["reader.toSummary"]?.element?.accessibilityPerformPress() == true else {
                throw failure("The long preview hid the way back to the summary or interrupted editing.")
            }
            try wait("the verified chapter above the long original") { _ in
                visible("reader.toLatest") && visible("chapter.title") && visible("chapter") && visible("response")
            }
            guard editing(), first.slots["chapter.title"]?.node.text == title.text,
                  first.slots["chapter"]?.node.text == "We checked the page order and the bird index against the print layout.",
                  first.slots["response"]?.node.text == answer.text, first.slots["reader.toSummary"] == nil,
                  first.slots["reader.toLatest"]?.element?.accessibilityPerformPress() == true else {
                throw failure("The jump missed the verified summary, lost the draft or hid Latest.")
            }
            try wait("the same last plate after returning to Latest") { _ in atLatest() }
            guard editing(), let earlier = first.slots["reader.toSummary"]?.element else {
                throw failure("Returning to Latest disturbed the selected reply.")
            }
            let before = fixture.emptyReads
            fixture.withholdSummary()
            try wait("the original result after withdrawal") { _ in
                fixture.emptyReads > before && first.slots["speaker"]?.node.text.contains("Last result") == true
            }
            guard editing(), first.slots["chapter"] == nil, first.slots["pending.response"] == nil,
                  first.slots["reader.toSummary"] == nil, first.slots["reader.toLatest"] == nil,
                  !earlier.accessibilityPerformPress() else {
                throw failure("A withdrawn chapter kept a live jump or disturbed the reply.")
            }

            try fixture.reply(0, pending: "The new **cover** clears the trim.")
            try wait("the same cover update in the pinned card and conversation") { surfaces in
                let line = "The new cover clears the trim."
                guard let grid = surfaces.first(where: { $0.slots[id] != nil }),
                      let tile = grid.slots["detail." + id]?.node, !tile.visibleRect.isEmpty,
                      let card = grid.slots[id]?.node else { return false }
                return tile.text == line && card.label.contains(line) && !card.label.contains("**cover**") &&
                    first.slots["pending.response"]?.node.text == line
            }
            guard first.slots["chapter.title"]?.node.text == title.text,
                  first.slots["response"]?.node.text == answer.text,
                  let question = first.slots["pending.request"]?.node, question.text == "Can you extend the sky?",
                  let status = first.slots["pending.status"]?.node, status.text == "Summarizing turn 4",
                  let preview = first.slots["pending.response"]?.node,
                  preview.passage?.runs.contains(where: { $0.strong }) == true,
                  question.rect.minX > preview.rect.minX, question.rect.maxY < status.rect.minY,
                  status.rect.maxY < preview.rect.minY, first.slots["reader.summaries"] == nil,
                  first.slots["summary.gap"] == nil,
                  first.editor?.textView === field, field.string == draft, field.selectedRange() == selection,
                  window.firstResponder === field, fixture.submissions.isEmpty else {
                throw failure("A pending turn hid the completed result or disturbed the draft.")
            }
            try capture("scene-pending")

            // spec[verify session.timeline.chapter-reader] spec[verify summary.final.fallback]
            // Turn 4 has a permitted final reply, but the digest still ends at 3.
            let excerpt = "The new cover clears the trim."
            try fixture.reply(0, excerpt: excerpt)
            try wait("the previous summary above the newer reply") { _ in
                first.slots["turn.summary"]?.node.text == answer.text &&
                    first.slots["response"]?.node.text == excerpt
            }
            guard let liveChapter = first.slots["chapter"]?.node,
                  let label = first.slots["turn.label"]?.node, label.text.contains("3"),
                  let result = first.slots["turn.summary"]?.node,
                  let source = first.slots["speaker"]?.node, source.text.contains("Reply preview"),
                  let newerReply = first.slots["response"]?.node,
                  first.slots["summary.gap"]?.node.text == "No summary yet for turn 4.",
                  liveChapter.rect.maxY < label.rect.minY, label.rect.maxY < result.rect.minY,
                  result.rect.maxY < source.rect.minY, source.rect.maxY < newerReply.rect.minY,
                  first.slots.values.filter({ $0.node.text == answer.text }).count == 1,
                  first.slots.values.filter({ $0.node.text == excerpt }).count == 1,
                  first.slots["reader.summaries"] != nil,
                  first.slots.keys.allSatisfy({ !$0.hasPrefix("pending.") }),
                  first.editor?.textView === field, field.string == draft, field.selectedRange() == selection,
                  window.firstResponder === field, fixture.submissions.isEmpty else {
                throw failure("The newer reply displaced a summary or the selected draft.")
            }
            try capture("scene-newer-reply")
            // An indexed turn can outlive both its original and its excerpt.
            try fixture.reply(0, gap: true)
            try wait("the completed turn without a newer excerpt") { _ in
                first.slots["response"]?.node.text == answer.text && first.slots["turn.summary"] == nil
            }
            guard let gap = first.slots["summary.gap"]?.node,
                  gap.text == "No summary yet for turn 4.", gap.label == gap.text,
                  let previous = first.slots["response"]?.node, previous.rect.maxY < gap.rect.minY,
                  first.slots["reader.summaries"] != nil, first.slots["turn.label"] == nil,
                  first.slots.values.allSatisfy({ $0.node.text != excerpt }),
                  first.editor?.textView === field, field.string == draft, field.selectedRange() == selection,
                  window.firstResponder === field, fixture.submissions.isEmpty else {
                throw failure("The reader lost the summary gap or retained a withdrawn reply.")
            }
            try capture("scene-summary-gap")
            try fixture.reply(1)
            let revised = try reader()
            guard revised === first, revised.editor?.textView === field, field.string == draft,
                  revised.slots["turn.summary"] == nil, revised.slots["turn.label"] == nil,
                  revised.slots["reader.summaries"] == nil, revised.slots["summary.gap"] == nil,
                  revised.slots.keys.allSatisfy({ !$0.hasPrefix("pending.") }),
                  field.selectedRange() == selection, fixture.reads == reads,
                  let correction = revised.slots["composer.note"]?.node.rect,
                  let enclosing = revised.slots["composer.editor"]?.node.rect,
                  correction.minY > enclosing.maxY,
                  revised.slots["composer.send"]?.node.enabled == false,
                  window.firstResponder === field else {
                throw failure("A live update replaced the editor, draft or selection.")
            }
            try capture("scene-live")

            // spec[verify summary.reader.disclosure] spec[verify summary.reader.recovery]
            fixture.restore(originals: true)
            fixture.store.summaries.update(store: fixture.store, force: true)
            let control = "response.original"
            try wait("turn four's original reply control") { _ in
                first.slots[control]?.node.text == "Original" && visible(control)
            }
            guard editing(), fixture.originalReads == 0,
                  first.slots[control]?.node.label == "Show original reply for turn 4",
                  first.slots[control]?.element?.accessibilityPerformPress() == true else {
                throw failure("The reader fetched a reply before it was requested or lost its draft.")
            }
            try wait("a retry for the same turn") { _ in
                first.slots[control]?.node.text == "Try again" && visible(control + ".label")
            }
            guard editing(), fixture.originalReads == 1, first.slots["response"]?.node.text == fixture.latest,
                  first.slots[control + ".text"] == nil else {
                throw failure("A failed original read hid the current summary.")
            }
            try capture("scene-original-retry")
            guard first.slots[control]?.element?.accessibilityPerformPress() == true else {
                throw failure("The original reply could not be requested again.")
            }
            try wait("the original below the summary") { _ in
                first.slots[control + ".text"]?.node.text == fixture.originalReply && visible(control + ".text")
            }
            guard editing(), fixture.originalReads == 2, first.slots[control]?.node.text == "Hide",
                  let summary = first.slots["response"]?.node, summary.text == fixture.latest,
                  let full = first.slots[control + ".text"]?.node, summary.rect.maxY < full.rect.minY else {
                throw failure("The original replaced its summary or interrupted the draft.")
            }
            try capture("scene-original")
            guard first.slots[control]?.element?.accessibilityPerformPress() == true else {
                throw failure("The reader could not close the original.")
            }
            try wait("the same summary after hiding the reply") { _ in
                first.slots[control]?.node.text == "Original" && first.slots[control + ".text"] == nil
            }
            guard editing(), fixture.originalReads == 2, first.slots["response"]?.node.text == fixture.latest else {
                throw failure("Closing the original read another reply or disturbed the draft.")
            }
            // spec[verify session.timeline.chapter-reader] spec[verify session.timeline.live-history]
            let earlierKey = VaporScene.Earlier.key
            guard editing(), fixture.earlierReads == 0,
                  first.slots[earlierKey]?.node.text == "Show turns 1–3",
                  first.slots[earlierKey]?.element?.accessibilityPerformPress() == true else {
                throw failure("The earlier turns were read without a press or their control disappeared.")
            }
            try wait("the earlier turns retry") { _ in
                first.slots[earlierKey]?.node.text == "Try again" && visible("earlier.status")
            }
            guard editing(), fixture.earlierReads == 1, first.slots["response"]?.node.text == fixture.latest,
                  first.slots["chapter"] != nil, first.slots["earlier.body.1"] == nil else {
                throw failure("An empty chapter read hid a known answer.")
            }
            try capture("scene-turns-retry")
            guard first.slots[earlierKey]?.element?.accessibilityPerformPress() == true else {
                throw failure("No current chapter retry.")
            }
            try wait("the earlier turns in the current chapter") { _ in
                first.slots[earlierKey]?.node.text == "Hide turns 1–3" && visible("earlier.body.3")
            }
            let earlierRows = fixture.earlierAnswers.indices.compactMap { first.slots["earlier.body.\($0 + 1)"]?.node }
            guard editing(), fixture.earlierReads == 2, fixture.originalReads == 2,
                  earlierRows.map(\.text) == fixture.earlierAnswers,
                  zip(earlierRows, earlierRows.dropFirst()).allSatisfy({ a, b in a.rect.maxY < b.rect.minY }),
                  let bottom = earlierRows.last, let currentResponse = first.slots["response"]?.node,
                  let label = first.slots["speaker"]?.node, label.text.contains("Turn 4  ·  Summary"),
                  currentResponse.text == fixture.latest, bottom.rect.maxY < label.rect.minY,
                  label.rect.maxY < currentResponse.rect.minY,
                  first.slots.values.filter({ $0.node.text == fixture.latest }).count == 1 else {
                throw failure("Earlier replies changed the draft, appeared out of order or repeated the current turn.")
            }
            try capture("scene-turns")
            guard first.slots[earlierKey]?.element?.accessibilityPerformPress() == true else {
                throw failure("The turn list could not close.")
            }
            try wait("the current turn on its own") { _ in
                first.slots[earlierKey]?.node.text == "Show turns 1–3" &&
                    first.slots.keys.allSatisfy { !$0.hasPrefix("earlier.") }
            }
            guard editing(), fixture.earlierReads == 2, first.slots["response"]?.node.text == fixture.latest else {
                throw failure("Folding earlier turns changed the editor or read a new page.")
            }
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
            try capture("scene-withdrawn")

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
            try capture("scene-reopened")
            guard current.accessibilityPerformPress() else { throw failure("Reply did not reach the new offer.") }
            _ = current.accessibilityPerformPress()
            try wait("exactly one submitted reply") { _ in
                fixture.submissions == [reply] && second.slots["outgoing"]?.node.text == reply
            }
        }
        return paths + [last.path]
    }
}
#endif
