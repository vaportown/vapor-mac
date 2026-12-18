// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Darwin
import Sparkle
import SwiftUI
import VaporMacCore
import VaporML
import VaporUI

/// Borderless Raycast/Linear-style floating panel anchored below the menu bar status item.
final class FloatingPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isReleasedWhenClosed = false
        isMovableByWindowBackground = false
        hidesOnDeactivate = false
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// AppKit can accept an order request while WindowServer keeps the panel off screen.
    func isPresented(on screen: NSScreen?) -> Bool {
        guard isVisible, isOnActiveSpace, occlusionState.contains(.visible),
              alphaValue > 0, !isMiniaturized, !NSApp.isHidden, windowNumber > 0,
              let screen, screen.visibleFrame.contains(NSPoint(x: frame.midX, y: frame.midY)) else { return false }
        guard let windows = CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(windowNumber)) as? [[String: Any]],
              let window = windows.first,
              window[kCGWindowIsOnscreen as String] as? Bool == true,
              (window[kCGWindowAlpha as String] as? Double ?? 0) > 0,
              let bounds = window[kCGWindowBounds as String] as? [String: Any],
              let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
              let display = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        else { return false }
        return CGDisplayBounds(display.uint32Value).contains(CGPoint(x: rect.midX, y: rect.midY))
    }
}

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    /// Read before the store below writes anything, to tell a new install from an update.
    private let welcomeAtLaunch = OnboardingPolicy.showsAtLaunch(
        completed: UserDefaults.standard.bool(forKey: OnboardingPolicy.completedKey),
        existingDefaultsKeys: UserDefaults.standard.dictionaryRepresentation().keys)
    private let keepAwake = KeepAwakeController(
        defaults: .standard,
        handoffURL: KeepAwakeHandoff.url(besidePendingDispatches: PendingDispatchStore.appURL()))
    private var bridgeKeepAwakeOnTerminate = false
    private var onboarding: OnboardingWindowController?
    private var localWindow: OnDeviceWindow?
    private var pendingLocalSetup = false
    #if DEBUG
    private let store = PoolStore(allowConnections: !MenuBarJourney.isRequested && !SpeechServiceJourney.isRequested, marksURL: SessionMarksStore.appURL(),
                                  pendingDispatchesURL: PendingDispatchStore.appURL(),
                                  relaunchDraftURL: RelaunchDraft.url(besidePendingDispatches: PendingDispatchStore.appURL()),
                                  currentDraftURL: PendingDispatchStore.appURL()?.deletingLastPathComponent().appendingPathComponent("current-prompt.json"),
                                  modelDefaults: MenuBarJourney.isRequested || SpeechServiceJourney.isRequested ? nil : .standard)
    #else
    private let store = PoolStore(marksURL: SessionMarksStore.appURL(), pendingDispatchesURL: PendingDispatchStore.appURL(),
                                  relaunchDraftURL: RelaunchDraft.url(besidePendingDispatches: PendingDispatchStore.appURL()),
                                  currentDraftURL: PendingDispatchStore.appURL()?.deletingLastPathComponent().appendingPathComponent("current-prompt.json"), modelDefaults: .standard)
    #endif
    private let overlayCoordinator = VaporOverlayCoordinator()
    private let menuSessionFocus = MenuSessionFocus()
    private var statusItem: NSStatusItem?
    /// The microphone is open for dictation: the menu bar icon carries a red mark.
    private var isMicrophoneOpen = false
    private var panel: FloatingPanel?
    private var panelPresentation: Task<Void, Never>?
    private var previousFrontmostApp: NSRunningApplication?
    /// The last other app that was in front, so closing the main window can hand the
    /// screen back to it instead of leaving this app in front with nothing to show.
    private var lastOtherFrontmostApp: NSRunningApplication?
    private var appActivationObserver: NSObjectProtocol?
    /// This user's session leaving the console: an open service recording pauses.
    private var recordingObservers: [NSObjectProtocol] = []
    private var inAppClickMonitor: Any?
    private var lastNotificationClick = Date.distantPast
    private var pendingReopen: DispatchWorkItem?
    /// Read from the bundle once; the badge changes far more often than the icon.
    private lazy var menuBarIcon: NSImage? = loadMenuBarIcon()
    private var shownBadge: PoolBadgeState?
    private var dogfoodWindow: NSWindow?
    private var sigusr1Source: DispatchSourceSignal?
    private var updaterController: SPUStandardUpdaterController?
    /// Holds an update's relaunch while a recording is open.
    private let updateGate = UpdateRecordingGate()
    private var updaterDelegate: UpdaterDelegate?
    private let panelShortcut = PanelShortcutController.shared
    private var escapeKeyMonitor: Any?
    private var clickOutsideMonitor: Any?
    /// Decides which clicks outside the panel close it (see `OutsidePressTracker`).
    private var outsidePress = OutsidePressTracker()
    /// One physical click on the menu bar icon toggles the panel once.
    private var toggleGate = PanelToggleGate()
    private var isClosingPanel = false
    private var mainWindowController: MainWindowController?
    private var mainWindowDriver: MainWindowDriver?
    private var publicWorkflowWindow: NSWindow?
    private var readyForPageLinks = false
    private var pendingPageLink: WorkspacePageLink?
    private var openPageTask: Task<Void, Never>?

    private static var isWindowMode: Bool {
        ProcessInfo.processInfo.environment["VAPOR_MAC_WINDOW_MODE"] == "1"
    }

    /// Opens the main window at launch, for the UI harness.
    private static var opensMainWindowAtLaunch: Bool {
        ProcessInfo.processInfo.environment["VAPOR_MAC_MAIN_WINDOW"] == "1"
    }

    private static func snapshotOutputDirectory(from arguments: [String]) -> String? {
        guard let idx = arguments.firstIndex(of: "--render-snapshots"),
              arguments.indices.contains(idx + 1) else {
            return nil
        }
        return arguments[idx + 1]
    }

    private static func marketingOutputDirectory(from arguments: [String]) -> String? {
        guard let idx = arguments.firstIndex(of: "--render-marketing"),
              arguments.indices.contains(idx + 1) else {
            return nil
        }
        return arguments[idx + 1]
    }

    static func main() {
        if CommandLine.arguments.dropFirst().first == "--serve-local-agent" {
            guard CommandLine.arguments.count == 2 else { Foundation.exit(64) }
            OnDeviceHost.serveUntilIdle()
        }
        if CommandLine.arguments.dropFirst().first == "--workflow" {
            guard CommandLine.arguments.count == 3 else {
                FileHandle.standardError.write(Data("Usage: Vapor --workflow LINK\n".utf8))
                exit(64)
            }
            PublicWorkflowWindow.run(reference: CommandLine.arguments[2])
            return
        }
        if let launch = ScopedSessionsLaunch(arguments: CommandLine.arguments) {
            ScopedSessionsWindow.run(launch)
            return
        }
        if CommandLine.arguments.dropFirst().first == SelectedPDFPreview.launchFlag {
            guard CommandLine.arguments.count == 3, let size = SelectedPDFPreview.Size(rawValue: CommandLine.arguments[2]) else { exit(2) }
            exit(SelectedPDFPreview.drawFirstPage(size: size) ? 0 : 1)
        }
        if CommandLine.arguments.dropFirst().elementsEqual(["--launch-check"]) {
            // The bundler runs this before publishing a signed build. The kernel has already
            // accepted the signature, entitlements, and provisioning profile to get here, and
            // dyld has loaded every linked framework. Exit before touching AppKit.
            if Bundle.main.bundleURL.pathExtension == "app", PDFRenderer.installed?.prepare() == nil {
                FileHandle.standardError.write(Data("Vapor could not verify its PDF renderer.\n".utf8))
                exit(1)
            }
            print("Vapor launch check: ok \(LaunchCheck.codeSigningStatus())")
            Foundation.exit(0)
        }
        if CommandLine.arguments.dropFirst().first == "--install-search-model" {
            guard CommandLine.arguments.count == 2 else {
                FileHandle.standardError.write(Data("Usage: Vapor --install-search-model\n".utf8))
                Foundation.exit(64)
            }
            Task { @MainActor in
                do {
                    try await NativeModelCatalog.install("embeddinggemma-2")
                    print("Installed and verified the local embedding model.")
                    Foundation.exit(0)
                } catch {
                    FileHandle.standardError.write(Data("Search model installation failed: \(error.localizedDescription)\n".utf8))
                    Foundation.exit(1)
                }
            }
            dispatchMain()
        }
        if CommandLine.arguments.dropFirst().first == "--transcribe-meeting" {
            guard CommandLine.arguments.count == 2, getenv("SSH_CONNECTION") == nil,
                  getenv("SSH_TTY") == nil else { Foundation.exit(64) }
            do { try CloudHostLinker.requirePerson() } catch { Foundation.exit(1) }
            Task { @MainActor in Foundation.exit(await TerminalDictation.runMeeting()) }
            dispatchMain()
        }
        if CommandLine.arguments.dropFirst().elementsEqual(["--dictate-prompt"]) {
            Task { @MainActor in Foundation.exit(await TerminalDictation.run()) }
            dispatchMain()
        }
        VaporFonts.register()
        let app = NSApplication.shared

        if let outputDir = marketingOutputDirectory(from: CommandLine.arguments) {
            setenv("VAPOR_DAEMON_URL", "http://127.0.0.1:7845", 1)
            setenv("VAPOR_BROWSER_URL", "http://127.0.0.1:7846", 1)
            app.setActivationPolicy(.prohibited)
            do {
                for path in try MarketingRenderer.renderAll(to: outputDir) {
                    print(path)
                }
                Foundation.exit(0)
            } catch {
                fputs("error: \(error.localizedDescription)\n", stderr)
                Foundation.exit(1)
            }
        }

        if let outputDir = snapshotOutputDirectory(from: CommandLine.arguments) {
            setenv("VAPOR_DAEMON_URL", "http://127.0.0.1:7845", 1)
            setenv("VAPOR_BROWSER_URL", "http://127.0.0.1:7846", 1)
            app.setActivationPolicy(.prohibited)
            do {
                let paths = try SnapshotRenderer.renderAll(to: outputDir)
                for path in paths {
                    print(path)
                }
                Foundation.exit(0)
            } catch {
                fputs("error: \(error.localizedDescription)\n", stderr)
                Foundation.exit(1)
            }
        }

        app.setActivationPolicy(isWindowMode ? .regular : .accessory)
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if OnDeviceHost.acceptsSetup(urls) {
            if readyForPageLinks { showLocalChat() } else { pendingLocalSetup = true }
            return
        }
        if let url = urls.last, PublicWorkflowSelection.isReference(url) {
            publicWorkflowWindow?.close()
            let window = PublicWorkflowWindow.make(reference: url.absoluteString)
            publicWorkflowWindow = window
            window.center()
            window.makeKeyAndOrderFront(nil)
            return
        }
        guard let link = urls.last.flatMap(WorkspacePageLink.init) else { return }
        if readyForPageLinks { openPage(link) } else { pendingPageLink = link }
    }

    private func openPage(_ link: WorkspacePageLink) {
        openPageTask?.cancel()
        let client = store.client
        let generation = store.connectionGeneration
        openPageTask = Task { @MainActor [weak self] in
            guard let self, self.store.allowConnections, !self.store.state.subscriptionRequired,
                  await client.canOpenWorkspaceLink(link, knownHosts: self.store.state.hosts),
                  !Task.isCancelled, generation == self.store.connectionGeneration,
                  client.mode == self.store.client.mode, !self.store.state.subscriptionRequired else { return }
            self.navigate(.page(WorkspacePageHandoff(link: link, mode: client.mode)))
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        keepAwake.start()
        defer {
            readyForPageLinks = true
            if let link = pendingPageLink { pendingPageLink = nil; openPage(link) }
            if pendingLocalSetup { pendingLocalSetup = false; showLocalChat() }
        }
        NSApp.appearance = VaporAppearanceModel.shared.appearance
        if NotificationManager.isBundledApp {
            let delegate = UpdaterDelegate(store: store, gate: updateGate)
            delegate.onInstall = { [weak self] in
                NSApplication.shared.activate(ignoringOtherApps: true)
                self?.updaterController?.checkForUpdates(nil)
            }
            updaterDelegate = delegate
            updaterController = SPUStandardUpdaterController(
                startingUpdater: true,
                updaterDelegate: delegate,
                userDriverDelegate: delegate
            )
            // Usage data and crash reports: nothing is sent until the panel's first-run
            // notice has been shown, and only from the release-signed app.
            TelemetryController.shared.configure(
                app: .vaporMac, installMethod: .dmg, updateMethod: .sparkle,
                consentStore: TelemetryConsentFile(url: TelemetryConsentFile.defaultURL()),
                cachesFolder: "town.vapor.mac")
            NotificationManager.shared.registerDelegateIfBundled()
        }

        // Pasted images and long pasted text are kept as files so agents can read them;
        // week-old ones are no longer needed.
        Task.detached(priority: .utility) {
            ComposerAttachmentStore.pruneOldFiles()
        }

        NotificationManager.shared.onNotificationClick = { [weak self] in
            guard let self else { return }
            // The click also reaches the app as a "reopen"; the panel is the answer to
            // a notification, not the main window as well.
            self.lastNotificationClick = Date()
            self.pendingReopen?.cancel()
            self.pendingReopen = nil
            self.showPanel(source: "notification")
        }

        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier
        {
            lastOtherFrontmostApp = front
        }

        appActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                guard let self, let app,
                      app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
                self.lastOtherFrontmostApp = app
            }
        }

        // A fast user switch or sleep ends even an explicitly backgrounded recording.
        recordingObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.store.speechServiceLink.sessionResigned()
                self?.store.closeMicrophone(.ownerGone)
            }
        })
        recordingObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.store.closeMicrophone(.ownerGone) }
        })

        // The panel closes on a click anywhere else. Clicks in other apps come through
        // the global monitor; a click in this app's own main window never does.
        inAppClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            if let self, self.panel?.isVisible == true || self.panelPresentation != nil,
               let window = event.window, window === self.mainWindowController?.window {
                self.closePanel(reason: "click_main_window", restoreFocus: false)
            }
            return event
        }

        // spec[impl platform.launch.mvp]
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.target = self
            button.action = #selector(togglePanel(_:))
        }
        statusItem = item
        updateStatusIcon(for: store.state.statusBadge)

        // Losing focus pauses a take unless the person chose background recording.
        // Closing the composer's window always ends capture.
        let center = NotificationCenter.default
        center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] event in
            guard let window = event.object as? NSWindow else { return }
            MainActor.assumeIsolated { self?.store.speechWindowClosing(ObjectIdentifier(window)) }
        }
        for name in [NSWindow.didResignKeyNotification, NSApplication.didResignActiveNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.store.enforceSpeechOwner() }
            }
        }

        let panelRect = NSRect(x: 0, y: 0, width: VaporTheme.panelWidth, height: VaporTheme.panelHeight)
        let floatingPanel = FloatingPanel(contentRect: panelRect)
        let hostingView = NSHostingView(rootView: makeRootView())
        hostingView.frame = panelRect
        hostingView.wantsLayer = true
        hostingView.layerContentsRedrawPolicy = .onSetNeedsDisplay
        floatingPanel.contentView = hostingView
        panel = floatingPanel

        store.onBadgeChange = { [weak self] badge in
            self?.updateStatusIcon(for: badge)
        }
        store.onMicrophoneOpenChange = { [weak self] open in
            guard let self else { return }
            self.isMicrophoneOpen = open
            self.updateStatusIcon(for: self.shownBadge ?? self.store.state.statusBadge, force: true)
        }
        updateGate.localChat = store.localChat
        store.onDictationHoldChange = { [weak self] holds in
            self?.updateGate.dictationActiveChanged(holds)
        }
        updaterDelegate?.onWillRelaunch = { [weak self] in
            self?.keepAwake.prepareForRelaunch()
        }
        updaterDelegate?.onUpdateAborted = { [weak self] in
            self?.keepAwake.cancelRelaunchHandoff()
        }
        updateGate.beforeRelaunch = { [weak self] in
            self?.store.keepDraftForRelaunch()
            self?.keepAwake.prepareForRelaunch()
        }
        updateGate.onHoldChange = { [weak self] held in
            guard let self else { return }
            if held {
                self.store.showNotice(UpdateHoldNotices.held(forChat: self.updateGate.isChatActive,
                    relaunchNow: { [weak self] in self?.updateGate.relaunchNow() }))
            } else if UpdateHoldNotices.isUpdateHoldNotice(self.store.notice) {
                self.store.dismissNotice()
            }
        }
        updateGate.onAskAgain = { [weak self] in
            guard let self else { return }
            self.store.showNotice(UpdateHoldNotices.askAgain(
                forChat: self.updateGate.isChatActive,
                relaunchNow: { [weak self] in self?.updateGate.relaunchNow() },
                keepWaiting: { [weak self] in self?.updateGate.keepWaiting() }))
        }
        store.onOpenMainWindow = { [weak self] pane, taskId in
            self?.showMainWindow(pane: pane, selecting: taskId)
        }
        store.onNavigate = { [weak self] in self?.navigate($0) }
        store.onShowOnboarding = { [weak self] in self?.showOnboarding() }
        store.onOpenLocalWindow = { [weak self] in self?.showLocalChat() }
        store.start()

        installDiagnosticsSignalHandler()

        // A new install opens the welcome; harness and journey runs never do.
        let personLaunch = NotificationManager.isBundledApp && !Self.isWindowMode && !Self.opensMainWindowAtLaunch
            && ProcessInfo.processInfo.environment["VAPOR_DAEMON_URL"] == nil && store.allowConnections
        if personLaunch { Task { await store.localChat.host.startSharing() } }
        let welcomeShown = welcomeAtLaunch && personLaunch && !pendingLocalSetup
        if welcomeShown {
            showOnboarding()
        }
        // Needs-you notifications are on until the person turns them off. An install that
        // skipped the welcome has never been asked, so macOS asks once here.
        if personLaunch {
            let store = self.store
            Task { @MainActor in
                let result = await NotificationLaunch.prepare(enabled: store.notificationsEnabled,
                                                              welcomeShown: welcomeShown,
                                                              center: NotificationManager.shared)
                store.recorder.record(level: .info, event: "notifications_at_launch",
                                      detail: "enabled=\(store.notificationsEnabled) macos=\(result)")
            }
        }

        if Self.isWindowMode {
            openDogfoodWindow()
        }
        if Self.opensMainWindowAtLaunch {
            showMainWindow()
            let environment = ProcessInfo.processInfo.environment
            if let shot = environment["VAPOR_MAC_MAIN_WINDOW_SHOT"], !shot.isEmpty {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(2.5))
                    self?.mainWindowController?.writeEvidence(to: shot)
                    // An unattended run may also drive the window with its own events.
                    if let script = MainWindowDriver.scriptPath(in: environment),
                       let self, let controller = self.mainWindowController {
                        let driver = MainWindowDriver(
                            controller: controller,
                            store: self.store,
                            outputDirectory: URL(fileURLWithPath: shot).deletingLastPathComponent()
                        )
                        self.mainWindowDriver = driver
                        await driver.run(scriptAt: script)
                    }
                }
            }
        }

        panelShortcut.log = { [weak self] event, detail in
            self?.store.recordPanelEvent(event, detail: detail)
        }
        panelShortcut.onStateChange = { [weak self] _ in
            self?.updateStatusToolTip()
        }
        panelShortcut.start { [weak self] in
            self?.handleGlobalHotkey()
        }

        // A menu's search field takes the keyboard; when the menu closes, the prompt gets
        // it back, so typing and Command-Return keep working.
        overlayCoordinator.onSearchMenuDismiss = { [weak self] in
            guard let self, !self.isClosingPanel else { return }
            self.store.promptFocusRequest &+= 1
        }

        escapeKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else {
                return event
            }
            // The Settings shortcut recorder takes every key in its window, Escape included.
            if self.panelShortcut.isRecording(in: event.window) {
                return event
            }
            let isPanelEvent = self.panel?.isVisible == true && event.window === self.panel
            let isDogfoodEvent = self.dogfoodWindow?.isVisible == true && event.window === self.dogfoodWindow
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            if let window = self.localWindow?.window, window === event.window {
                guard (window.firstResponder as? NSTextView)?.hasMarkedText() != true else { return event }
                if (event.keyCode == 36 || event.keyCode == 76), modifiers == [.command] {
                    if !event.isARepeat { VaporComposerTextView.submit(in: window, onDevice: true) }
                    return nil
                }
                guard event.keyCode == MainWindowKeys.escapeKey, modifiers.isEmpty else { return event }
                if !event.isARepeat, !self.store.localChat.escape() { window.performClose(nil) }
                return nil
            }
            guard isPanelEvent || isDogfoodEvent else {
                return event
            }
            // While an input method is composing, Return, Escape and the arrows belong to
            // it: they confirm, cancel or move through its candidates.
            let editor = event.window?.firstResponder as? NSTextView
            if editor?.hasMarkedText() == true {
                return event
            }
            // One press leaves one layer, even when the key stays down.
            if event.keyCode == MainWindowKeys.escapeKey {
                guard modifiers.isEmpty else { return event }
                if event.isARepeat || self.store.speechEscape() { return nil }
            }
            if self.overlayCoordinator.handleKeyDown(event) { return nil }
            if self.overlayCoordinator.routesToControl(event) { return event }
            if self.store.localChat.showsPanel {
                if event.keyCode == MainWindowKeys.escapeKey {
                    if !self.store.localChat.escape() { self.store.leaveLocalChat() }
                    return nil
                }
                if modifiers == [.command], event.charactersIgnoringModifiers == "/" {
                    self.store.leaveLocalChat()
                    return nil
                }
            }
            if modifiers == [.command], event.charactersIgnoringModifiers == "/" {
                self.store.openModelPicker(in: self.overlayCoordinator, inMenu: true)
                return nil
            }
            if modifiers == [.command], event.charactersIgnoringModifiers?.lowercased() == "o" {
                self.showMainWindow()
                return nil
            }
            if modifiers == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "b" {
                Task { await self.store.openVaporBrowser() }
                return nil
            }
            if (event.keyCode == 36 || event.keyCode == 76), modifiers == [.command],
               MainWindowKeys.allowsWindowSend(isTyping: editor?.isEditable == true,
                                              isComposerFocused: editor is VaporComposerTextView)
            {
                if !event.isARepeat {
                    VaporComposerTextView.submit(in: event.window, onDevice: self.store.localChat.showsPanel)
                }
                return nil
            }
            guard event.keyCode == 53 else {
                return event
            }
            if modifiers.isEmpty {
                if self.store.browsingPromptHistory {
                    self.store.browsingPromptHistory = false
                    self.store.promptFocusRequest &+= 1
                    return nil
                }
                if let window = event.window, self.menuSessionFocus.leavePrompt(self.store, window: window) { return nil }
            }
            if isPanelEvent {
                self.closePanel(reason: "escape")
            }
            return nil
        }
        #if DEBUG
        MenuBarJourney.startIfRequested(button: item.button, panel: { [weak self] in self?.panel },
                                        microphone: { [weak self] open in self?.store.onMicrophoneOpenChange?(open) })
        SpeechServiceJourney.startIfRequested()
        #endif
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        store.refreshSpeechAccessMessage()
        Task { [weak self] in await self?.store.refreshAfterPortal() }
    }

    func applicationDidHide(_ notification: Notification) {
        if store.isPopoverOpen || panelPresentation != nil {
            closePanel(reason: "app_hidden", restoreFocus: false)
        }
        store.closeMicrophone(.focusLost)
    }

    /// Opening the app again while it runs (Finder, Spotlight, the Dock) shows the main
    /// window: the menu bar icon is already there for the panel.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // A click on one of this app's notifications is delivered as a reopen too, before
        // or after the click itself. Wait a moment so the two can be told apart.
        guard Date().timeIntervalSince(lastNotificationClick) > 1 else { return false }
        pendingReopen?.cancel()
        let reopen = DispatchWorkItem { [weak self] in
            self?.pendingReopen = nil
            self?.showMainWindow()
        }
        pendingReopen = reopen
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: reopen)
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    // MARK: - Main window

    private func showLocalChat() {
        pendingReopen?.cancel()
        closePanel(reason: "open_local_chat", restoreFocus: false)
        let controller = localWindow ?? OnDeviceWindow(chat: store.localChat)
        localWindow = controller
        controller.show()
    }

    private func showOnboarding() {
        if onboarding == nil {
            let controller = OnboardingWindowController(store: store)
            controller.onOpenPanel = { [weak self] in self?.showPanel(source: "onboarding", focusPrompt: true) }
            onboarding = controller
        }
        closePanel(reason: "onboarding", restoreFocus: false)
        onboarding?.show()
    }

    private func navigate(_ destination: MainWindowModel.Navigation.Destination) {
        if case .host(let host) = destination {
            // Switching the menu filter alone should leave the window in the background.
            guard let model = mainWindowController?.model else {
                if store.canSelectHost(host) { store.selectHost(host) }
                return
            }
            model.request(destination, store: store)
            if model.pendingNavigation != nil { showMainWindow() }
            return
        }
        showMainWindow()
        mainWindowController?.model.request(destination, store: store)
    }

    // spec[impl platform.launch.mvp]
    private func showMainWindow(pane: MainPane? = nil, selecting taskId: String? = nil, on screen: NSScreen? = nil) {
        if !NSApp.isActive,
           let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier
        {
            lastOtherFrontmostApp = front
        }
        // The panel gives way without handing focus back to the app behind it.
        if store.isPopoverOpen || panel?.isVisible == true || panelPresentation != nil {
            closePanel(reason: "open_app", restoreFocus: false)
        }
        let controller = mainWindowController ?? MainWindowController(
            store: store,
            managesActivationPolicy: !Self.isWindowMode,
            canCheckForUpdates: { [weak self] in self?.updaterController != nil },
            onCheckForUpdates: { [weak self] in
                NSApplication.shared.activate(ignoringOtherApps: true)
                self?.updaterController?.checkForUpdates(nil)
            },
            onQuit: { NSApplication.shared.terminate(nil) }
        )
        controller.onClosed = { [weak self] in
            self?.mainWindowDidClose()
        }
        mainWindowController = controller
        controller.show(pane: pane, selecting: taskId, on: screen)
    }

    /// With its window closed the app is a menu bar app again and has nothing in front.
    /// Hand the screen back to the app the person was last in, as closing the panel does.
    private func mainWindowDidClose() {
        let statusWindow = statusItem?.button?.window
        let otherWindowVisible = NSApp.windows.contains { win in
            win.isVisible
                && win !== panel
                && win !== mainWindowController?.window
                && win !== statusWindow
                && (win.canBecomeKey || win.canBecomeMain)
        }
        guard NSApp.isActive, panel?.isVisible != true, !otherWindowVisible,
              let app = lastOtherFrontmostApp, !app.isTerminated, !app.isHidden else { return }
        NSApp.yieldActivation(to: app)
        app.activate()
    }

    @objc func menuShowSettings(_ sender: Any?) { showMainWindow(pane: .settings) }
    @objc func menuNewSession(_ sender: Any?) { showMainWindow(pane: .newSession) }
    @objc func menuShowSessions(_ sender: Any?) { showMainWindow(pane: .sessions) }

    @objc func menuFocusFilter(_ sender: Any?) {
        showMainWindow()
        mainWindowController?.model.request(.filter, store: store)
    }

    @objc func menuOpenBrowser(_ sender: Any?) {
        Task { await store.openVaporBrowser() }
    }

    @objc func menuCheckForUpdates(_ sender: Any?) {
        NSApplication.shared.activate(ignoringOtherApps: true)
        updaterController?.checkForUpdates(nil)
    }

    /// Command-W closes whichever of the app's windows has the keyboard; the panel has no
    /// close button of its own for the system to press.
    @objc func menuCloseWindow(_ sender: Any?) {
        if let panel, panel.isVisible, panel.isKeyWindow {
            closePanel(reason: "close_key")
        } else {
            NSApp.keyWindow?.performClose(sender)
        }
    }

    /// Menu items are asked before their key equivalents fire, so this is also what
    /// keeps Command-Delete available when editing text.
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(menuOpenSelected(_:)):
            return mainWindowController?.canPerform(.open) == true
        case #selector(menuPinSelected(_:)):
            return mainWindowController?.canPerform(.pin) == true
        case #selector(menuArchiveSelected(_:)):
            // In the archive view the same key and item unarchive.
            menuItem.title = mainWindowController?.model.showsArchive == true ? "Unarchive" : "Archive"
            return mainWindowController?.canPerform(.archive) == true
        case #selector(menuToggleArchive(_:)), #selector(menuLargerCells(_:)), #selector(menuSmallerCells(_:)):
            return mainWindowController?.canChangeGrid == true
        case #selector(menuFocusFilter(_:)):
            // From the panel this would close it and raise the window behind it.
            return mainWindowController?.isKey == true
        case #selector(menuCheckForUpdates(_:)):
            return updaterController != nil
        default:
            return true
        }
    }

    private func selectedSession(for command: MainWindowController.SessionCommand) -> TaskRecord? {
        guard let controller = mainWindowController, controller.canPerform(command) else { return nil }
        return controller.model.selectedTask(store)
    }

    @objc func menuOpenSelected(_ sender: Any?) {
        guard let task = selectedSession(for: .open) else { return }
        Task { await store.focusTask(task) }
    }

    /// Archive keeps the session and its record; it only leaves the live grid. In the
    /// archive view the same item unarchives.
    @objc func menuArchiveSelected(_ sender: Any?) {
        guard let task = selectedSession(for: .archive), let model = mainWindowController?.model else { return }
        if model.showsArchive {
            model.unarchive(task, store: store)
        } else {
            model.archive(task, store: store)
        }
    }

    @objc func menuPinSelected(_ sender: Any?) {
        guard let task = selectedSession(for: .pin), let model = mainWindowController?.model else { return }
        model.togglePin(task, store: store)
    }

    @objc func menuToggleArchive(_ sender: Any?) {
        guard mainWindowController?.canChangeGrid == true else { return }
        mainWindowController?.model.request(.archive, store: store)
    }

    @objc func menuLargerCells(_ sender: Any?) {
        guard mainWindowController?.canChangeGrid == true else { return }
        guard let model = mainWindowController?.model else { return }
        model.zoom(1)
    }

    @objc func menuSmallerCells(_ sender: Any?) {
        guard mainWindowController?.canChangeGrid == true else { return }
        guard let model = mainWindowController?.model else { return }
        model.zoom(-1)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        bridgeKeepAwakeOnTerminate = KeepAwakeController.shouldBridgeTermination(
            appleEvent: NSAppleEventManager.shared().currentAppleEvent)
        let pending = store.finishSpeechForQuit()
        let edit = store.localChat.pendingFileChange
        guard pending != nil || edit != nil else { return .terminateNow }
        Task {
            await edit?.value
            let saved = await pending?.value ?? true
            if !saved {
                bridgeKeepAwakeOnTerminate = false
                keepAwake.cancelRelaunchHandoff()
            }
            sender.reply(toApplicationShouldTerminate: saved)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        for observer in recordingObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        store.closeMicrophone(.ownerGone)
        if bridgeKeepAwakeOnTerminate {
            keepAwake.prepareForRelaunch()
        }
        keepAwake.stop()
        // The quit can no longer be cancelled: a recording the speech service holds is a quit.
        store.speechServiceLink.sayGoodbye()
        store.flushPendingDispatches()
        sigusr1Source?.cancel()
        sigusr1Source = nil
        panelShortcut.stop()
        removeClickOutsideMonitor()
        if let escapeKeyMonitor {
            NSEvent.removeMonitor(escapeKeyMonitor)
            self.escapeKeyMonitor = nil
        }
    }

    private func makeRootView() -> some View {
        RootPopoverView(store: store, keepAwake: keepAwake, overlayCoordinator: overlayCoordinator)
            .environment(menuSessionFocus)
    }

    private func installDiagnosticsSignalHandler() {
        signal(SIGUSR1, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        source.setEventHandler { [weak self] in
            Task { @MainActor in
                self?.store.writeDiagnosticsSnapshot(to: nil)
            }
        }
        source.resume()
        sigusr1Source = source
    }

    private func openDogfoodWindow() {
        let hostingController = NSHostingController(rootView: makeRootView())
        let size = NSSize(width: VaporTheme.panelWidth, height: VaporTheme.panelHeight)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Vapor Dogfood"
        window.backgroundColor = VaporTheme.panelNSColor
        window.contentViewController = hostingController
        window.setContentSize(size)
        window.center()
        window.makeKeyAndOrderFront(nil)
        dogfoodWindow = window
        store.setPopoverOpen(true)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    private func handleGlobalHotkey() {
        // The file chooser belongs to the open panel; closing the panel under it would
        // strand it.
        if revealAttachmentChooser() { return }
        guard let panel else { showMainWindow(pane: .newSession); return }
        if panel.isPresented(on: panel.screen) && (panel.isKeyWindow || NSApplication.shared.isActive) {
            closePanel(reason: "hotkey")
            return
        }
        showPanel(source: "hotkey", focusPrompt: true)
    }

    @objc private func togglePanel(_ sender: AnyObject?) {
        guard toggleGate.allow(at: ProcessInfo.processInfo.systemUptime) else { return }
        if revealAttachmentChooser() { return }
        let anchor = panelAnchor(for: NSApp.currentEvent)
        // Option-click goes straight to the main window.
        if NSApp.currentEvent?.modifierFlags.contains(.option) == true {
            showMainWindow(on: anchor?.screen)
            return
        }
        if panel?.isPresented(on: anchor?.screen) == true {
            closePanel(reason: "icon")
        } else {
            showPanel(source: "icon", anchor: anchor)
        }
    }

    private func revealAttachmentChooser() -> Bool {
        guard let chooser = store.attachmentChooser ?? store.localChat.chooser else { return false }
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        NSApp.activate(ignoringOtherApps: true)
        chooser.makeKeyAndOrderFront(nil)
        return true
    }

    /// The menu bar icon's frame on screen, a little generous, so a click that lands on its
    /// edge still counts as a click on the icon.
    private var statusItemScreenFrame: CGRect? {
        guard let button = statusItem?.button, let window = button.window else { return nil }
        let frame = window.convertToScreen(button.convert(button.bounds, to: nil))
        guard frame.width > 0, frame.height > 0 else { return nil }
        return frame.insetBy(dx: -4, dy: -6)
    }

    private typealias PanelAnchor = (screen: NSScreen, point: NSPoint, hitArea: CGRect?)

    private func panelAnchor(for event: NSEvent? = nil) -> PanelAnchor? {
        let screens = NSScreen.screens
        let mouse = event?.cgEvent?.unflippedLocation ?? NSEvent.mouseLocation
        let button = statusItemScreenFrame
        // With separate Spaces the system can deliver a click through the button on a different display.
        if let event, [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp].contains(event.type),
           let screen = screens.first(where: { $0.frame.contains(mouse) }),
           mouse.y >= min(screen.visibleFrame.maxY, screen.frame.maxY - NSStatusBar.system.thickness) {
            if let button, button.contains(mouse) {
                return (screen, NSPoint(x: button.midX, y: screen.visibleFrame.maxY), button)
            }
            let width = statusItem?.button?.bounds.width ?? NSStatusBar.system.thickness
            let hitArea = CGRect(x: mouse.x - width, y: screen.frame.maxY - NSStatusBar.system.thickness - 6,
                                 width: 2 * width, height: NSStatusBar.system.thickness + 6)
            return (screen, NSPoint(x: mouse.x, y: screen.visibleFrame.maxY), hitArea)
        }
        if let button, let screen = screens.first(where: { $0.frame.contains(NSPoint(x: button.midX, y: button.midY)) }) {
            return (screen, NSPoint(x: button.midX, y: min(button.midY, screen.visibleFrame.maxY)), button)
        }
        guard let screen = screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main else { return nil }
        return (screen, NSPoint(x: screen.visibleFrame.midX, y: screen.visibleFrame.maxY), nil)
    }

    private func showPanel(source: String, focusPrompt: Bool = false, anchor suppliedAnchor: PanelAnchor? = nil) {
        // A menu bar app runs for days; the daily count is taken when the panel opens.
        TelemetryController.shared.becameActive()
        panelPresentation?.cancel()
        guard let panel, let anchor = suppliedAnchor ?? panelAnchor() else {
            showMainWindow(pane: focusPrompt ? .newSession : nil)
            return
        }
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousFrontmostApp = front
        }
        store.recordPanelEvent("panel_requested", detail: source)
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        positionPanel(panel, at: anchor)
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        store.setPopoverOpen(true)
        installClickOutsideMonitor(anchor: anchor.hitArea)
        if focusPrompt {
            store.shouldFocusPrompt = true
        }
        panelPresentation = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self, !Task.isCancelled else { return }
            if !self.store.isChoosingFiles, !panel.isPresented(on: anchor.screen) {
                self.store.recordPanelEvent("panel_retry", detail: source)
                NSApp.activate(ignoringOtherApps: true)
                panel.makeKeyAndOrderFront(nil)
                panel.orderFrontRegardless()
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled else { return }
            }
            self.panelPresentation = nil
            // The chooser can now cover the panel because the user opened it successfully.
            guard !self.store.isChoosingFiles else { return }
            if panel.isPresented(on: anchor.screen) {
                self.store.recordPanelEvent("panel_opened", detail: source)
            } else {
                self.store.recordPanelEvent("panel_recovery", detail: "main_window")
                self.showMainWindow(pane: focusPrompt ? .newSession : nil, on: anchor.screen)
            }
        }
    }

    private func closePanel(reason: String = "request", restoreFocus: Bool = true) {
        panelPresentation?.cancel()
        panelPresentation = nil
        if panel?.isVisible == true || store.isPopoverOpen {
            store.recordPanelEvent("panel_closed", detail: reason)
        }
        isClosingPanel = true
        overlayCoordinator.dismiss()
        isClosingPanel = false
        panel?.orderOut(nil)
        removeClickOutsideMonitor()
        store.setPopoverOpen(false)
        store.enforceSpeechOwner()
        // The panel never activates Vapor, so the app the person was using is still
        // active, or they just clicked into another one. Hand focus back only if Vapor
        // took it (a file chooser, an alert) and the main window is not up in front.
        let mainWindowIsUp = mainWindowController?.isVisible == true && NSApp.isActive
        if restoreFocus, NSApp.isActive, !mainWindowIsUp,
           let prev = previousFrontmostApp, !prev.isTerminated
        {
            prev.activate()
        }
        previousFrontmostApp = nil
    }

    private func positionPanel(_ panel: FloatingPanel, at anchor: PanelAnchor) {
        let panelWidth = VaporTheme.panelWidth
        let panelHeight = VaporTheme.panelHeight
        let screenMargin: CGFloat = 10
        let menuBarGap: CGFloat = 6

        let visible = anchor.screen.visibleFrame
        let x = max(visible.minX + screenMargin, min(anchor.point.x - panelWidth / 2, visible.maxX - panelWidth - screenMargin))
        let y = min(visible.maxY - menuBarGap - panelHeight,
                    max(visible.minY + screenMargin, anchor.point.y - menuBarGap - panelHeight))
        panel.setFrame(NSRect(x: x.rounded(), y: y.rounded(), width: panelWidth, height: panelHeight), display: true)
    }

    private func installClickOutsideMonitor(anchor: CGRect?) {
        removeClickOutsideMonitor()
        outsidePress = OutsidePressTracker()
        // A click in another app closes the panel when the button comes up, so a file can
        // be dragged in. The release of the click that opened the panel, and any click on
        // the menu bar icon, are not ours: on current macOS the icon lives in a system
        // process, so those clicks are reported here as clicks in another app.
        clickOutsideMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown]
        ) { [weak self] event in
            let type = event.type
            let location = event.cgEvent?.unflippedLocation ?? NSEvent.mouseLocation
            MainActor.assumeIsolated {
                guard let self, let panel = self.panel, panel.isVisible || self.panelPresentation != nil else { return }
                let pressEvent: OutsidePressTracker.Event
                switch type {
                case .leftMouseDown: pressEvent = .leftDown(location)
                case .leftMouseDragged: pressEvent = .leftDragged
                case .leftMouseUp: pressEvent = .leftUp(location)
                default: pressEvent = .rightDown(location)
                }
                let decision = self.outsidePress.handle(
                    pressEvent,
                    panel: panel.frame,
                    anchor: anchor
                )
                // A file chooser opened from the panel is this app's own window in
                // another process; a click in it is not a click away from the panel.
                guard decision == .close, !self.store.isChoosingFiles else { return }
                self.closePanel(reason: "click_outside", restoreFocus: false)
            }
        }
    }

    private func removeClickOutsideMonitor() {
        if let clickOutsideMonitor {
            NSEvent.removeMonitor(clickOutsideMonitor)
            self.clickOutsideMonitor = nil
        }
    }

    private func loadMenuBarIcon() -> NSImage? {
        let candidateBundles: [Bundle] = {
            var bundles: [Bundle] = [Bundle.main]
            if let resURL = Bundle.main.resourceURL?.appendingPathComponent("VaporMac_VaporApp.bundle"),
               let resBundle = Bundle(url: resURL)
            {
                bundles.append(resBundle)
            }
            if let execDir = Bundle.main.executableURL?.deletingLastPathComponent(),
               let devBundle = Bundle(url: execDir.appendingPathComponent("VaporMac_VaporApp.bundle"))
            {
                bundles.append(devBundle)
            }
            return bundles
        }()
        for bundle in candidateBundles {
            if let url = bundle.url(forResource: "MenuBarIcon@2x", withExtension: "png")
                ?? bundle.url(forResource: "MenuBarIcon", withExtension: "png"),
               let img = NSImage(contentsOf: url)
            {
                img.size = NSSize(width: 18, height: 18)
                img.isTemplate = true
                return img
            }
        }
        return nil
    }

    /// The tooltip names the shortcut that opens the panel, as currently set.
    private func updateStatusToolTip() {
        guard let button = statusItem?.button else { return }
        let base = shownBadge.map(TaskPresentation.badgeDescription) ?? "Vapor"
        button.toolTip = panelShortcut.state.toolTip(base: base)
    }

    /// The menu bar item shows the plain icon, dimmed when the daemon is unreachable, and a
    /// count badge only while sessions are waiting on the person.
    private func updateStatusIcon(for badge: PoolBadgeState, force: Bool = false) {
        guard let button = statusItem?.button, force || badge != shownBadge else { return }
        shownBadge = badge
        let badgeDescription = TaskPresentation.badgeDescription(badge)
        // A recording mark drawn by the app whenever the microphone is open.
        let description = isMicrophoneOpen ? "\(badgeDescription), recording" : badgeDescription

        if let custom = menuBarIcon {
            button.image = custom
        } else {
            let fallback = NSImage(
                systemSymbolName: badge == .offline ? "cloud.slash" : "cloud.fill",
                accessibilityDescription: description
            )
            fallback?.isTemplate = true
            button.image = fallback
        }
        button.image?.accessibilityDescription = description
        button.appearsDisabled = (badge == .offline)
        updateStatusToolTip()
        button.setAccessibilityLabel(description)

        // The Dock icon, shown while the main window is open, carries the same count.
        if case .needsYou(let count) = badge, count > 0 {
            NSApp.dockTile.badgeLabel = TaskPresentation.badgeText(count: count)
        } else {
            NSApp.dockTile.badgeLabel = nil
        }

        var count: Int?
        if case .needsYou(let waiting) = badge { count = waiting }
        if count != nil || isMicrophoneOpen {
            button.imagePosition = .imageLeading
            button.attributedTitle = StatusItemBadge.title(count: count, recording: isMicrophoneOpen)
        } else {
            button.imagePosition = .imageOnly
            button.attributedTitle = NSAttributedString(string: "")
        }
    }
}

struct RootPopoverView: View {
    let store: PoolStore
    let keepAwake: KeepAwakeController
    let overlayCoordinator: VaporOverlayCoordinator

    init(
        store: PoolStore,
        keepAwake: KeepAwakeController,
        overlayCoordinator: VaporOverlayCoordinator = VaporOverlayCoordinator()
    ) {
        self.store = store
        self.keepAwake = keepAwake
        self.overlayCoordinator = overlayCoordinator
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: VaporTheme.panelCornerRadius, style: .continuous)

        ZStack(alignment: .topLeading) {
            PoolView(store: store, keepAwake: keepAwake, overlayCoordinator: overlayCoordinator)
                .environment(overlayCoordinator)
                .environment(\.markdownLinkPreviews, store.allowConnections ? MarkdownPreviewLoader.shared : nil)
                .frame(width: VaporTheme.panelWidth, height: VaporTheme.panelHeight, alignment: .top)

            VaporMenuOverlayHost(coordinator: overlayCoordinator)
                .frame(width: VaporTheme.panelWidth, height: VaporTheme.panelHeight, alignment: .topLeading)
        }
        .coordinateSpace(name: "vaporPanel")
        .vaporSessionSlots(tasks: store.state.filteredTasks, client: store.allowConnections ? store.client : nil,
                           hostId: store.state.selectedHostId, visible: store.isPopoverOpen)
        .frame(width: VaporTheme.panelWidth, height: VaporTheme.panelHeight, alignment: .top)
        .clipped()
        .background(VaporTheme.panelBg)
        .clipShape(shape)
        .overlay(
            shape
                .strokeBorder(VaporTheme.panelRim, lineWidth: 1)
                .allowsHitTesting(false)
        )
    }
}
