// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI
import VaporViewport

/// Owns the main window: builds it on first use, turns the app into a regular one (Dock
/// icon, app switcher, menu bar) while it is open, and handles its keyboard.
@MainActor
final class MainWindowController: NSObject, NSWindowDelegate {
    let model = MainWindowModel()
    let overlayCoordinator = VaporOverlayCoordinator()

    private let store: PoolStore
    private let canCheckForUpdates: () -> Bool
    private let onCheckForUpdates: () -> Void
    private let onQuit: () -> Void
    /// False in the dogfood harness, where the app is already a regular one.
    private let managesActivationPolicy: Bool

    private(set) var window: NSWindow?
    private var keyMonitor: Any?

    private static let frameName = "VaporMainWindow"

    init(
        store: PoolStore,
        managesActivationPolicy: Bool,
        canCheckForUpdates: @escaping () -> Bool,
        onCheckForUpdates: @escaping () -> Void,
        onQuit: @escaping () -> Void
    ) {
        self.store = store
        self.managesActivationPolicy = managesActivationPolicy
        self.canCheckForUpdates = canCheckForUpdates
        self.onCheckForUpdates = onCheckForUpdates
        self.onQuit = onQuit
        super.init()
        // A menu's search field takes the keyboard; when the menu closes, the prompt
        // gets it back if the prompt is what is on screen.
        overlayCoordinator.onSearchMenuDismiss = { [weak self] in
            guard let self, self.paneKind == .newSession, self.store.isConnected else { return }
            self.store.promptFocusRequest &+= 1
        }
    }

    /// Called once the window has closed and the app is a menu bar app again.
    var onClosed: (() -> Void)?

    /// An editable field in the window holds the keyboard. Selected read-only text, such
    /// as a prompt being copied, does not count: the list keeps its keys.
    var isEditingText: Bool {
        (window?.firstResponder as? NSTextView)?.isEditable == true
    }

    /// Keep Command-Delete available to text fields when editing.
    func canPerform(_ command: SessionCommand) -> Bool {
        guard isKey, model.pane == .sessions, let task = model.selectedTask(store) else { return false }
        switch command {
        case .open: return SessionActions.canOpenInRex(task)
        case .archive: return !isEditingText
        case .pin: return !isEditingText && !model.showsArchive
        }
    }

    enum SessionCommand { case open, archive, pin }

    /// Cell size and the archive switch act on the grid, not on a field being typed in.
    var canChangeGrid: Bool { isKey && !model.sessionsCovered && !isEditingText }

    var isVisible: Bool { window?.isVisible == true }
    var isKey: Bool { window?.isKeyWindow == true }

    // MARK: - Showing

    /// Brings the window forward, optionally on a pane or a session.
    func show(pane: MainPane? = nil, selecting taskId: String? = nil, on screen: NSScreen? = nil) {
        let report = store.featureReporter()
        let window = self.window ?? makeWindow()
        self.window = window
        bindGrid(in: window)
        model.navigate(pane: pane, selecting: taskId, store: store)

        if managesActivationPolicy, NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
            NSApp.mainMenu = MainMenuBuilder.build()
            if case .needsYou(let count) = store.state.statusBadge, count > 0 {
                NSApp.dockTile.badgeLabel = TaskPresentation.badgeText(count: count)
            } else {
                NSApp.dockTile.badgeLabel = nil
            }
        }
        store.recordPanelEvent("main_window_opened", detail: taskId != nil ? "session" : "\(pane.map { "\($0)" } ?? "front")")
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        let wasVisible = window.isVisible
        if !wasVisible, !window.styleMask.contains(.fullScreen) {
            // A window closed in full screen never reported leaving it; measure again
            // so New session cannot sit under the window buttons.
            model.windowButtonsInset = 78
            Self.measureChrome(window, into: model)
        }
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        if screen != nil, !window.isOnActiveSpace, !window.styleMask.contains(.fullScreen) {
            window.collectionBehavior.insert(.moveToActiveSpace)
        }
        if let screen, !screen.visibleFrame.contains(NSPoint(x: window.frame.midX, y: window.frame.midY)),
           !window.styleMask.contains(.fullScreen) {
            var frame = window.frame
            frame.origin = NSPoint(x: screen.visibleFrame.midX - frame.width / 2, y: screen.visibleFrame.midY - frame.height / 2)
            window.setFrame(window.constrainFrameRect(frame, to: screen), display: false)
        }
        window.makeKeyAndOrderFront(nil)
        if let outcome = TelemetryFeature.openedWindow(wasVisible: wasVisible, visible: window.isVisible) {
            report(outcome)
        }
        NSApp.activate(ignoringOtherApps: true)
        installKeyMonitor()
        syncVisibility()
        if !wasVisible {
            settleInitialFocus(in: window)
        }
    }

    /// Tells the store whether the window can actually be seen. A window that is
    /// minimised, hidden with the app, fully covered or behind a locked screen must not
    /// keep the clock ticking and the usage probes running.
    private func syncVisibility() {
        guard let window else {
            store.isMainWindowOpen = false
            return
        }
        store.isMainWindowOpen = window.isVisible && !window.isMiniaturized
            && window.occlusionState.contains(.visible)
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        syncVisibility()
    }

    func windowDidMiniaturize(_ notification: Notification) {
        syncVisibility()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        syncVisibility()
    }

    /// A window that has just opened gives the keyboard to the session list, so arrows,
    /// J and K and Return work at once. AppKit would otherwise put the cursor in the
    /// first text field it finds, the filter. With nothing to list, or on New session,
    /// the prompt takes it instead.
    private func settleInitialFocus(in window: NSWindow) {
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, window.isVisible else { return }
            if self.paneKind == .newSession, self.store.isConnected {
                self.store.promptFocusRequest &+= 1
            } else if self.model.pane == .sessions, !self.model.isFilterFocused {
                self.leaveEditor(in: window)
            }
        }
    }

    /// For the smoke run: draws the window as it is on screen, title bar included, to a
    /// file, with a few facts about its state beside it. Asked for with
    /// `VAPOR_MAC_MAIN_WINDOW_SHOT=PATH.png`.
    func writeEvidence(to path: String) {
        guard let window, let frameView = window.contentView?.superview else { return }
        let bounds = frameView.bounds
        if let rep = frameView.bitmapImageRepForCachingDisplay(in: bounds) {
            frameView.cacheDisplay(in: bounds, to: rep)
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: path), options: .atomic)
            }
        }
        let policy: String = switch NSApp.activationPolicy() {
        case .regular: "regular"
        case .accessory: "accessory"
        case .prohibited: "prohibited"
        @unknown default: "unknown"
        }
        let facts: [String: Any] = [
            "visible": window.isVisible,
            "key": window.isKeyWindow,
            "activation_policy": policy,
            "app_active": NSApp.isActive,
            "main_menu_items": NSApp.mainMenu?.items.map(\.title) ?? [],
            "titlebar_height": Double(model.titlebarHeight),
            "window_buttons_inset": Double(model.windowButtonsInset),
            "frame": [Double(window.frame.width), Double(window.frame.height)],
            "sessions_listed": model.ordered(store).count,
            "selected": model.selection ?? "",
            "connected": store.isConnected,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: facts, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: URL(fileURLWithPath: path + ".json"), options: .atomic)
        }
    }

    func close() {
        window?.performClose(nil)
    }

    private func makeWindow() -> NSWindow {
        let size = MainWindowMetrics.defaultSize
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        Self.configureChrome(window)
        window.delegate = self

        let root = MainWindowView(
            store: store,
            model: model,
            overlayCoordinator: overlayCoordinator,
            canCheckForUpdates: canCheckForUpdates(),
            onCheckForUpdates: onCheckForUpdates,
            onQuit: onQuit
        )
        let hosting = NSHostingView(rootView: root)
        Self.configureContent(hosting)
        window.contentView = hosting
        window.setContentSize(size)
        window.contentMinSize = MainWindowMetrics.minimumSize

        Self.measureChrome(window, into: model)

        window.setFrameAutosaveName(Self.frameName)
        if !window.setFrameUsingName(Self.frameName) {
            window.center()
        }
        return window
    }

    static func configureContent<Content: View>(_ hosting: NSHostingView<Content>) {
        // The window owns the restored frame and minimum size. The workspace
        // fills it, so avoid asking for minimum, ideal and maximum layouts.
        hosting.sizingOptions = []
        hosting.wantsLayer = true
        hosting.layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    // spec[impl ui.surfaces.shared]
    static func configureChrome(_ window: NSWindow) {
        VaporWindowChrome.configure(window, title: "Vapor", background: VaporTheme.panelNSColor,
                                    toolbarID: "VaporMainToolbar")
    }

    static func measureChrome(_ window: NSWindow, into model: MainWindowModel) {
        let metrics = VaporWindowChrome.metrics(in: window)
        model.titlebarHeight = metrics.height
        model.windowButtonsInset = metrics.buttonsInset
    }

    // MARK: - Window delegate

    func windowWillClose(_ notification: Notification) {
        removeKeyMonitor()
        overlayCoordinator.dismiss()
        store.isMainWindowOpen = false
        store.recordPanelEvent("main_window_closed", detail: "")
        // The close may have come from this app's own menu (Command-W), which must not
        // be torn down while its action is still running: finish on the next turn.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window?.isVisible != true else { return }
            if self.managesActivationPolicy {
                // Back to a menu bar app: no Dock icon and no app menu until it is opened again.
                NSApp.mainMenu = nil
                NSApp.setActivationPolicy(.accessory)
            }
            self.onClosed?()
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        overlayCoordinator.dismiss()
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        // No window buttons to clear in full screen.
        model.windowButtonsInset = 14
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        if let window {
            model.windowButtonsInset = 78
            Self.measureChrome(window, into: model)
        }
    }

    // MARK: - Keyboard

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window = self.window, event.window === window else { return event }
            return self.handleKeyDown(event, in: window)
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    func bindGrid(in window: NSWindow) {
        model.onGridPress = { [weak self, weak window] in
            guard let self, let window, (window.firstResponder as? NSTextView)?.hasMarkedText() != true else { return }
            self.leaveEditor(in: window)
        }
    }

    // spec[impl ui.focus.prompt]
    private func leaveEditor(in window: NSWindow) {
        store.cancelPromptFocus()
        guard window.makeFirstResponder(nil) else { return }
        model.isFilterFocused = false
        if model.pane == .newSession { model.pane = .sessions }
    }

    func handleKeyDown(_ event: NSEvent, in window: NSWindow) -> NSEvent? {
        // The Settings shortcut recorder takes every key in this window while it listens.
        if PanelShortcutController.shared.isRecording(in: window) { return event }
        let textView = window.firstResponder as? NSTextView
        // While an input method is composing, its keys are its own.
        if textView?.hasMarkedText() == true {
            return event
        }
        let plain = event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
        // One press leaves one layer, even when the key stays down.
        if event.keyCode == MainWindowKeys.escapeKey {
            guard plain else { return event }
            if event.isARepeat || store.speechEscape() { return nil }
        }
        if model.pendingNavigation != nil {
            if event.keyCode == MainWindowKeys.escapeKey { model.pendingNavigation = nil; return nil }
            return event
        }
        if overlayCoordinator.handleKeyDown(event) { return nil }
        if overlayCoordinator.routesToControl(event) { return event }
        // The Mission workspace owns its menus and text editing while it covers Sessions.
        if model.showsMissions { return event }
        if let scene = window.firstResponder as? VaporSceneView,
           scene.handlesActivation(event) || (plain && event.keyCode == MainWindowKeys.escapeKey && scene.selection.slot != nil) {
            return event
        }
        if event.modifierFlags.intersection([.command, .shift, .control, .option]) == .command, event.charactersIgnoringModifiers == "/" {
            store.openModelPicker(in: overlayCoordinator)
            return nil
        }

        // Escape belongs to the editor before it belongs to the conversation.
        // Expanded prompts and history have their own inner steps to unwind.
        if plain, event.keyCode == MainWindowKeys.escapeKey {
            if model.promptLayout == .grid, textView?.isEditable == true {
                leaveEditor(in: window)
                return nil
            }
            perform(.escape, in: window)
            return nil
        }
        let typing = textView?.isEditable == true
        let filtering = typing && !(textView is VaporComposerTextView) && model.isFilterFocused
        let gridVisible = (model.pane == .sessions || model.pane == .newSession) &&
            model.promptLayout == .grid && store.isConnected
        // Tab can leave New session while the same grid stays visible.
        let browse = plain && gridVisible && !typing
        if browse, event.keyCode == 115 || event.keyCode == 119 {
            store.cancelPromptFocus()
            model.moveToBoundary(last: event.keyCode == 119, store: store)
            return nil
        }

        let intent = MainWindowKeys.intent(
            keyCode: event.keyCode,
            characters: event.charactersIgnoringModifiers ?? "",
            command: event.modifierFlags.contains(.command),
            shift: event.modifierFlags.contains(.shift),
            option: event.modifierFlags.contains(.option),
            control: event.modifierFlags.contains(.control),
            context: MainWindowKeys.Context(
                pane: browse ? .sessions : paneKind,
                isTyping: typing,
                isFilterFocused: filtering,
                isComposerFocused: window.firstResponder is VaporComposerTextView,
                hasSelection: model.selectedTask(store) != nil,
                hasPendingSelection: model.pendingSelection.map { id in
                    model.drawnPending(store).contains { $0.id == id }
                } ?? false,
                hasMissionSelection: model.focusedMission(store) != nil
            )
        )
        guard let intent else { return event }
        perform(intent, in: window)
        return nil
    }

    var paneKind: MainWindowKeys.Pane {
        switch model.pane {
        case .mission: return .mission
        case .sessions:
            if model.isFilterFocused { return .sessions }
            return model.showsInitialComposer(store, compact: model.compactLayout) ? .newSession : .sessions
        case .newSession: return .newSession
        case .pool: return .pool
        case .forum: return .forum
        case .apps: return .apps
        case .settings: return .settings
        }
    }

    private func perform(_ intent: MainWindowKeys.Intent, in window: NSWindow) {
        switch intent {
        case .newSession:
            model.navigate(pane: .newSession, store: store)
        case .focusFilter:
            store.cancelPromptFocus()
            model.request(.filter, store: store)
        case .showSettings:
            model.navigate(pane: .settings, store: store)
        case .showSessions:
            model.navigate(pane: .sessions, store: store)
        case .moveSelectionAcross(let delta):
            store.cancelPromptFocus()
            model.moveSelection(by: delta, store: store, across: true)
        case .moveCell(let direction):
            if let key = model.focusedMission(store) {
                let columns = max(1, model.missionColumns)
                let delta = switch direction {
                case .left: -1
                case .right: 1
                case .up: -columns
                case .down: columns
                }
                model.missionGrid.step(key, by: delta, scope: model.missionGrid.dragScope)
                model.revealsSelection = true
                return
            }
            guard let task = model.selectedTask(store) else { return }
            let sections = model.gridSections(store, rows: model.arrangement(store))
            let row = max(1, sections.owner(of: task) == nil ? model.gridColumns : model.missionColumns)
            switch direction {
            case .left: model.step(task, by: -1, store: store)
            case .right: model.step(task, by: 1, store: store)
            case .up: model.step(task, by: -row, store: store)
            case .down: model.step(task, by: row, store: store)
            }
            model.revealsSelection = true
        case .togglePin:
            if let key = model.focusedMission(store) {
                model.missionGrid.togglePin(key, scope: model.missionGrid.dragScope)
                model.revealsSelection = true
            } else if let task = model.selectedTask(store), !model.showsArchive {
                model.togglePin(task, store: store)
            }
        case .toggleArchive:
            model.request(.archive, store: store)
        case .changeDensity(let delta):
            model.zoom(delta)
        case .fitSessions:
            model.chooseDensity(nil)
        case .showForum:
            model.navigate(pane: .forum, store: store)
        case .showPool:
            model.navigate(pane: .pool, store: store)
        case .showExtensions:
            model.request(.settings(.tools), store: store)
        case .openSessionMenu:
            if let key = model.focusedMission(store) {
                overlayCoordinator.keyboardContextMenuID = key.subject
            } else if let task = model.selectedTask(store) {
                if model.compactShowsDetail, !model.fieldDrafts.isEmpty {
                    model.request(.list(clearSelection: false), store: store)
                    return
                }
                model.compactShowsDetail = false
                overlayCoordinator.keyboardContextMenuID = model.cellMenuID(task, store: store)
            }
        case .openBrowser:
            Task { await store.openVaporBrowser() }
        case .moveSelection(let delta):
            store.cancelPromptFocus()
            model.moveSelection(by: delta, store: store)
        case .focusPanel:
            window.makeFirstResponder(nil)
            model.focusGridPanel(store)
        case .openSelected:
            guard let task = model.selectedTask(store), SessionActions.canOpenInRex(task) else {
                NSSound.beep()
                return
            }
            Task { await store.focusTask(task) }
        case .archiveSelected:
            if let task = model.selectedTask(store) {
                if model.showsArchive {
                    model.unarchive(task, store: store)
                } else {
                    model.archive(task, store: store)
                }
            }
        case .dispatch:
            VaporComposerTextView.submit(in: window)
        case .escape:
            store.cancelPromptFocus()
            if !model.handleEscape(store: store) {
                // Nothing to back out of: let go of whatever field holds the keyboard.
                window.makeFirstResponder(nil)
            } else if window.firstResponder is NSTextView, !model.isFilterFocused {
                window.makeFirstResponder(nil)
            }
        }
    }
}

/// The app's menu bar while the main window is open. The system requires one of a regular
/// app; it also gives text fields their standard editing keys.
@MainActor
enum MainMenuBuilder {
    static func build() -> NSMenu {
        let main = NSMenu()

        let app = NSMenu()
        app.addItem(withTitle: "About Vapor", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Settings…", action: #selector(AppDelegate.menuShowSettings(_:)), keyEquivalent: ",")
        app.addItem(withTitle: "Check for Updates…", action: #selector(AppDelegate.menuCheckForUpdates(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Hide Vapor", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = app.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        app.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit Vapor", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        add(app, titled: "Vapor", to: main)

        let file = NSMenu(title: "File")
        file.addItem(withTitle: "New Session", action: #selector(AppDelegate.menuNewSession(_:)), keyEquivalent: "n")
        file.addItem(.separator())
        file.addItem(withTitle: "Close Window", action: #selector(AppDelegate.menuCloseWindow(_:)), keyEquivalent: "w")
        add(file, titled: "File", to: main)

        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(.separator())
        // Enabled only while a prompt has the keyboard: the composer answers this action.
        let dictate = edit.addItem(withTitle: "Dictate", action: #selector(VaporComposerTextView.toggleSpeech(_:)), keyEquivalent: "c")
        dictate.keyEquivalentModifierMask = [.command, .shift]
        add(edit, titled: "Edit", to: main)

        let view = NSMenu(title: "View")
        view.addItem(withTitle: "Sessions", action: #selector(AppDelegate.menuShowSessions(_:)), keyEquivalent: "1")
        view.addItem(withTitle: "Filter Sessions", action: #selector(AppDelegate.menuFocusFilter(_:)), keyEquivalent: "k")
        let archived = view.addItem(withTitle: "Show Archived", action: #selector(AppDelegate.menuToggleArchive(_:)), keyEquivalent: "a")
        archived.keyEquivalentModifierMask = [.command, .shift]
        view.addItem(withTitle: "Larger Cells", action: #selector(AppDelegate.menuLargerCells(_:)), keyEquivalent: "=")
        view.addItem(withTitle: "Smaller Cells", action: #selector(AppDelegate.menuSmallerCells(_:)), keyEquivalent: "-")
        view.addItem(.separator())
        let browser = view.addItem(withTitle: "Open VaporBrowser", action: #selector(AppDelegate.menuOpenBrowser(_:)), keyEquivalent: "b")
        browser.keyEquivalentModifierMask = [.command, .shift]
        view.addItem(.separator())
        let fullScreen = view.addItem(withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullScreen.keyEquivalentModifierMask = [.command, .control]
        add(view, titled: "View", to: main)

        let session = NSMenu(title: "Session")
        let rex = session.addItem(withTitle: "Open in Rex", action: #selector(AppDelegate.menuOpenSelected(_:)), keyEquivalent: "r")
        rex.keyEquivalentModifierMask = [.command, .shift]
        session.addItem(withTitle: "Pin or Unpin", action: #selector(AppDelegate.menuPinSelected(_:)), keyEquivalent: "p")
        session.addItem(.separator())
        let archive = session.addItem(withTitle: "Archive", action: #selector(AppDelegate.menuArchiveSelected(_:)), keyEquivalent: "\u{8}")
        archive.keyEquivalentModifierMask = [.command]
        add(session, titled: "Session", to: main)

        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        window.addItem(.separator())
        window.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        add(window, titled: "Window", to: main)
        NSApp.windowsMenu = window

        return main
    }

    private static func add(_ menu: NSMenu, titled title: String, to main: NSMenu) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = menu
        main.addItem(item)
    }
}
