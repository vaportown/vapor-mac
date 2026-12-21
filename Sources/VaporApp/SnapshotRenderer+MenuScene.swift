// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

extension SnapshotRenderer {
    /// Use one real menu and its prompt through a live edit and a replacement.
    /// The open action records its destination without opening a second window.
    // spec[verify session.menu-bar.opens-app] spec[verify session.menu-bar.summaries]
    static func renderMenuScenes(to folder: URL) throws -> [String] {
        let now: UInt64 = 1_799_222_400
        let draft = "Find a paper supplier for the next issue."
        let title = "Check print margins"
        let revised = "Order binding samples"
        func proof(_ name: String, session: String, action: String, tick: UInt64) -> TaskRecord {
            TaskRecord(id: "proof", prompt: "Check the print proof", title: name, provider: .codex,
                       cwd: "/fixture/studio", project: "studio", rexSession: session,
                       state: .working, headline: action, createdAtSecs: now - 82, updatedAtSecs: tick)
        }
        let first = proof(title, session: "print", action: "Reading files", tick: now - 3)
        let other = TaskRecord(id: "delivery", prompt: "Check delivery times", title: "Plan shop deliveries",
                               provider: .claude, cwd: "/fixture/studio", project: "studio", rexSession: "shop",
                               state: .working, headline: "Working", createdAtSecs: now - 91, updatedAtSecs: now - 15)
        let store = makeStore(nowSecs: now, tasks: [first, other], dispatchPrompt: draft)
        guard !store.allowConnections else { throw failure("The menu must stay offline.") }
        var opened = [String]()
        store.onOpenMainWindow = { _, destination in if let destination { opened.append(destination) } }
        let offer = MenuSessionOffer(first, in: store)
        let menus = VaporOverlayCoordinator()
        let root = makeRoot(store: store, overlayCoordinator: menus)
            .environment(\.accessibilityEnabled, true)
            .transaction { $0.disablesAnimations = true }
            .preferredColorScheme(snapshotAppearance == .aqua ? .light : .dark)
        let size = CGSize(width: VaporTheme.panelWidth, height: VaporTheme.panelHeight)
        let names = ["scene-menu-reading", "scene-menu-actions", "scene-menu-returned"]
        let files = names.map { folder.appendingPathComponent($0 + ".png") }
        try renderPNG(view: root, to: files[2], size: size) { host in
            guard let window = host.window, !window.isVisible else { throw failure("Expected a hidden menu.") }

            @MainActor func prompt(_ view: NSView) -> VaporComposerTextView? {
                if let editor = view as? VaporComposerTextView, !editor.isSessionReply, editor.string == draft {
                    return editor
                }
                for child in view.subviews {
                    if let found = prompt(child) { return found }
                }
                return nil
            }

            @MainActor func wait(_ name: String, until check: ([VaporSceneView]) -> Bool) throws {
                let deadline = ContinuousClock.now + .seconds(3)
                repeat {
                    guard !window.isVisible, host.bounds.size == size else { throw failure("The menu moved or changed size.") }
                    host.layoutSubtreeIfNeeded()
                    if check(flushScenes(in: host)) { return }
                    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                } while ContinuousClock.now < deadline
                throw failure("Missing menu state: " + name)
            }

            @MainActor func find(_ name: String, in surfaces: [VaporSceneView]) -> VaporSceneView? {
                surfaces.first { !$0.isHiddenOrHasHiddenAncestor && !$0.visibleRect.isEmpty &&
                    $0.slots["menu.title"]?.node.text == name }
            }

            try wait("working sessions") { views in
                find(title, in: views)?.slots["menu.progress"]?.node.text == "Reading files" &&
                    find(other.title, in: views) != nil && prompt(host) != nil
            }
            let views = flushScenes(in: host)
            guard let row = find(title, in: views), let name = row.slots["menu.title"],
                  let editor = prompt(host), window.makeFirstResponder(editor),
                  offer.current(in: store) != nil else { throw failure("Missing menu prompt or current row.") }
            let selection = (draft as NSString).range(of: "paper")
            editor.setSelectedRange(selection)
            try writePNG(host, to: files[0], size: size)

            store.state.tasks = [proof(title, session: "print", action: "Searching", tick: now), other]
            try wait("live activity") { views in
                find(title, in: views)?.slots["menu.progress"]?.node.text == "Searching"
            }
            guard row.slots["menu.title"] === name, window.firstResponder === editor,
                  editor.selectedRange() == selection, offer.current(in: store) != nil else {
                throw failure("Updating activity replaced a title or changed the selection.")
            }
            menus.keyboardContextMenuID = offer.menuID
            try wait("session actions") { _ in
                menus.activeMenu?.id == offer.menuID && menus.activeMenu?.items.contains { $0.id == "archive.proof" } == true
            }
            try writePNG(host, to: files[1], size: size)

            store.state.tasks = [proof(revised, session: "binding", action: "Working", tick: now), other]
            try wait("replacement") { views in
                find(revised, in: views) != nil && find(title, in: views) == nil && !menus.isMenuOpen
            }
            guard offer.current(in: store) == nil, prompt(host) === editor, editor.selectedRange() == selection,
                  editor.string == draft, store.dispatchPrompt == draft, opened.isEmpty else {
                throw failure("A retired action or changed draft survived the handoff.")
            }
            let current = try element(in: host, id: "vapor.task.proof", enabled: true)
            let label = current.accessibilityLabel?() ?? ""
            guard label.contains(revised),
                  current.accessibilityPerformPress?() == true, opened == [first.hostIdentity],
                  !window.isVisible else { throw failure("Expected one current Open action.") }
        }
        return files.map(\.path)
    }
}
#endif
