// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

/// The first-run welcome window: what Vapor does, the installs it needs, the permissions
/// it asks for and why, then how to start. Opened once on a new install and from Settings.
@MainActor
final class OnboardingWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let store: PoolStore
    private let model = OnboardingModel()
    var onOpenPanel: (() -> Void)?

    init(store: PoolStore) {
        self.store = store
    }

    var isVisible: Bool { window?.isVisible == true }

    func show(page: OnboardingPage = .logins) {
        model.page = page
        let window = self.window ?? makeWindow()
        self.window = window
        store.isOnboardingOpen = true
        PermissionCenter.shared.startWatching()  // Idempotent: a second show() adds nothing.
        store.refreshRexInstalled()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    func close() { window?.performClose(nil) }

    func windowWillClose(_ notification: Notification) {
        store.isOnboardingOpen = false
        PermissionCenter.shared.stopWatching()
        // Closing counts as done: the person chose to skip, and Settings can reopen it.
        UserDefaults.standard.set(true, forKey: OnboardingPolicy.completedKey)
        window = nil
    }

    private func makeWindow() -> NSWindow {
        let size = NSSize(width: 660, height: 580)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "Welcome to Vapor"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.backgroundColor = VaporTheme.panelNSColor
        window.isReleasedWhenClosed = false
        window.isMovableByWindowBackground = true
        window.tabbingMode = .disallowed
        window.delegate = self
        let root = OnboardingView(store: store, model: model, permissions: PermissionCenter.shared,
                                  onFinish: { [weak self] in
                                      self?.close()
                                      self?.onOpenPanel?()
                                  })
        let hosting = NSHostingView(rootView: root)
        hosting.wantsLayer = true
        hosting.layerContentsRedrawPolicy = .onSetNeedsDisplay
        window.contentView = hosting
        window.contentMinSize = NSSize(width: 440, height: 420)
        window.setContentSize(size)
        window.center()
        return window
    }
}

@MainActor
@Observable
final class OnboardingModel {
    var page: OnboardingPage = .logins
}

struct OnboardingView: View {
    @Bindable var store: PoolStore
    @Bindable var model: OnboardingModel
    let permissions: PermissionCenter
    let onFinish: () -> Void
    var shortcutController: PanelShortcutController = .shared

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct LoginCheck: Equatable {
        let meters: Set<TrailRunways.Meter>
        let discovery: Int
    }

    private var loginCheck: LoginCheck? {
        guard store.managesProviderClients, store.state.hasInitialSnapshot,
              store.state.filteredAccounts.contains(where: { $0.provider == .antigravity && $0.id == "antigravity:local" })
        else { return nil }
        return LoginCheck(meters: TrailRunways.meters(in: store.state.filteredAccounts), discovery: store.accountDiscoveryRevision)
    }

    var body: some View {
        VStack(spacing: 0) {
            stepper.vaporPageMargin().padding(.top, 34).padding(.bottom, 16)
            VaporSmoothScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    switch model.page {
                    case .logins: logins
                    case .routing: routing
                    case .permissions: permissionsPage
                    case .ready: ready
                    }
                }
                .padding(.bottom, 16)
                .vaporPageMargin()
                .frame(maxWidth: 700)
                .frame(maxWidth: .infinity)
            }
            .id(model.page)
            footer
        }
        .background(VaporTheme.panelBg)
        .task(id: loginCheck) {
            if let loginCheck { await store.refreshTrailRunways(for: loginCheck.meters) }
        }
        .animation(VaporMotion.animation(VaporMotion.micro, reduceMotion: reduceMotion), value: model.page)
    }

    // MARK: - Chrome

    private var stepper: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                ForEach(OnboardingPage.allCases, id: \.self) { page in
                    HStack(spacing: 6) {
                        Circle()
                            .fill(page.rawValue <= model.page.rawValue ? VaporTheme.accent : VaporTheme.rule)
                            .frame(width: 6, height: 6)
                        Text(page.title.uppercased())
                            .font(VaporFont.regular(10))
                            .tracking(0.8)
                            .foregroundStyle(page == model.page ? VaporTheme.ink : VaporTheme.inkSubtle)
                    }
                    if page.next != nil {
                        Rectangle().fill(VaporTheme.rule).frame(width: 18, height: 0.5)
                    }
                }
            }
            .fixedSize()
            Text("\(model.page.rawValue + 1) of \(OnboardingPage.allCases.count) · \(model.page.title)")
                .font(VaporFont.regular(11))
                .foregroundStyle(VaporTheme.inkMuted)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Step \(model.page.rawValue + 1) of \(OnboardingPage.allCases.count), \(model.page.title)")
    }

    private var skipping: Bool {
        switch model.page {
        case .logins: store.setupChecklist?.isDone(.harness) == false
        case .routing: store.setupChecklist?.rexInstalled == false
        default: false
        }
    }

    private var nextLabel: String {
        if model.page == .ready { return "Open Vapor" }
        return skipping ? "Skip for now" : "Continue"
    }

    private var footer: some View {
        VStack(spacing: 0) {
            VaporHairline()
            HStack(spacing: 8) {
                if let previous = model.page.previous {
                    Button("Back") { model.page = previous }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary))
                        .keyboardShortcut(.leftArrow, modifiers: [.command])
                        .accessibilityIdentifier("vapor.onboarding.back")
                }
                Spacer()
                Button(nextLabel) { advance() }
                    .buttonStyle(VaporActionButtonStyle(variant: skipping ? .secondary : .inverted))
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("vapor.onboarding.continue")
            }
            .vaporPageMargin()
            .frame(height: 56)
            .background(VaporTheme.footerBg)
        }
    }

    private func advance() {
        if let next = model.page.next { model.page = next } else { onFinish() }
    }

    private func heading(_ title: String, _ subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(VaporFont.bold(20))
                .accessibilityAddTraits(.isHeader)
                .foregroundStyle(VaporTheme.ink)
            Text(subtitle)
                .font(VaporFont.reading(12))
                .foregroundStyle(VaporTheme.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.bottom, 14)
    }

    // MARK: - Pages

    // spec[impl onboarding.harness.first] spec[impl onboarding.harness.several]
    @ViewBuilder private var logins: some View {
        if store.needsLocalSetupMode {
            heading("Set up this Mac", "You can start a local session with one provider login.")
            LocalSetupModeAction(store: store)
        } else if let checklist = store.setupChecklist {
            let hasLogin = checklist.isDone(.harness)
            if !checklist.serviceReady {
                heading("Welcome to Vapor", "Start the service on this Mac, then choose one provider for your first coding session.")
            } else if hasLogin {
                heading("Ready to continue", "One login is enough. Add another here or later in Settings → Logins.")
            } else {
                heading("Choose a provider", "Vapor runs coding sessions with your own logins. Pick one provider to start.")
            }
            if !checklist.serviceReady {
                card(done: false, title: store.setupService.title(hasDaemon: store.localDaemonPath != nil),
                     detail: "The service runs your sessions and starts when you log in to this Mac.") {
                    SetupServiceActions(store: store)
                }
                .padding(.bottom, 10)
            }
            if !store.managesProviderClients {
                heading(checklist.harnesses.title, checklist.harnessDetail)
            } else if store.clientSetup.states.isEmpty {
                Text("Open Vapor from Applications to install providers and sign in on this Mac.")
                    .font(VaporFont.reading(12)).foregroundStyle(VaporTheme.inkMuted)
            } else {
                ProviderSetupView(store: store)
            }
            if checklist.harnesses.needsReview && !store.harnessLogin.isActive && !store.checkingAntigravity
                && !store.state.accounts.allSatisfy({ $0.isPreviousLogin || store.needsLoginCheck($0, at: store.nowSecs) }) {
                HStack(spacing: 10) {
                    Text(checklist.harnessDetail)
                        .font(VaporFont.reading(11.5)).foregroundStyle(VaporTheme.warn)
                    Button("Open Logins") { store.openMainWindow(pane: .pool) }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                        .accessibilityIdentifier("vapor.setup.reviewHarnesses")
                }.padding(.top, 10)
            }
        } else {
            heading("Set up your host", "Manage the Vapor service, Rex, and harnesses on the computer running your agents.")
            if store.connectionMode.isLocalLoopback, !store.isConnected {
                SetupServiceActions(store: store)
            }
        }
    }

    // spec[impl routing.config.visible]
    private var routing: some View {
        let selection = store.selectedProvider?.displayName ?? store.modelPreference.label
        return VStack(alignment: .leading, spacing: 0) {
            heading("Where your prompts go",
                    "Auto uses your ready login. If you have several, Vapor compares remaining usage, reset times, and active sessions.")
            feature(.pulse, "Your selection · \(selection)",
                    "Click \(selection) in the prompt box to choose a model before sending.")
            if let checklist = store.setupChecklist {
                card(done: checklist.rexInstalled, title: rexTitle(installed: checklist.rexInstalled),
                     detail: rexDetail) {
                    Button(store.rexInstallPhase.label) { store.installRex() }
                        .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                        .disabled(store.rexInstallPhase.isRunning)
                        .accessibilityIdentifier("vapor.setup.installRex")
                    if case .failed = store.rexInstallPhase {
                        Button("Download page") { store.openRexDownloadPage() }
                            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                    }
                }
                .padding(.top, 16)
            }
            FeatureDownloadsSection(downloads: store.featureDownloads)
                .padding(.top, 18)
        }
    }

    private func feature(_ glyph: VaporGlyph, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VaporGlyphIcon(glyph: glyph, size: 15)
                .foregroundStyle(VaporTheme.accent)
                .frame(width: 22)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(VaporFont.regular(13)).foregroundStyle(VaporTheme.ink)
                Text(detail).font(VaporFont.reading(11.5)).foregroundStyle(VaporTheme.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func rexTitle(installed: Bool) -> String {
        guard installed else { return "Install Rex to start a session" }
        if let url = store.rexAppURL, let version = RexInstaller.installedVersion(at: url) { return "Rex \(version) installed" }
        return "Rex installed"
    }

    private var rexDetail: String {
        if case .failed(let message) = store.rexInstallPhase { return message }
        return "Rex is the terminal where your sessions run. Vapor downloads it from Superlogical and verifies its signature."
    }

    private var permissionsPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            heading("Choose what Vapor can do",
                    "You can send prompts without these permissions. Change them any time in Settings.")
            VStack(spacing: 8) {
                ForEach(PermissionKind.allCases, id: \.self) { kind in
                    PermissionRow(kind: kind, permissions: permissions, store: store) {
                        if kind == .notifications { store.notificationsEnabled = true }
                    }
                    .onChange(of: permissions.status(kind)) { _, status in
                        // Allowed in System Settings, or before Vapor asked: Vapor's own switch follows.
                        if kind == .notifications, status.isGranted { store.notificationsEnabled = true }
                    }
                }
            }
            HStack(spacing: 6) {
                VaporGlyphIcon(glyph: .pass, size: 11).foregroundStyle(VaporTheme.ok)
                Text("No Accessibility, Input Monitoring, or Screen Recording access needed.")
                    .font(VaporFont.reading(11))
                    .foregroundStyle(VaporTheme.inkSubtle)
            }
            .padding(.top, 10)
        }
        .onAppear { permissions.refresh() }
    }

    static let examplePrompt = "How would you investigate a failing test? Give me a short checklist."

    private var canUseExample: Bool {
        store.setupChecklist?.isComplete == true && store.dispatchPrompt.isEmpty && store.composerAttachments.isEmpty
            && DispatchBar.canRecoverDraft(store) && store.speechInsertion == nil && store.meetingCapture == nil
            && !store.finishingMeeting && !store.isBusy
    }

    // spec[impl onboarding.end.menu-bar] spec[impl onboarding.shortcut.suggestion]
    private var ready: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let checklist = store.setupChecklist, !checklist.isComplete {
                heading("Finish setup before your first prompt",
                        "You can explore Vapor and come back through Settings → General → Review setup.")
                let needsLogin = !checklist.serviceReady || !checklist.isDone(.harness)
                Button(!checklist.serviceReady ? "Connect the service" : (needsLogin ? "Set up a login" : "Set up Rex")) {
                    model.page = needsLogin ? .logins : .routing
                }
                .buttonStyle(VaporActionButtonStyle(variant: .inverted))
                .accessibilityIdentifier("vapor.onboarding.finishSetup")
                .padding(.bottom, 16)
            } else if !store.isConnected {
                heading("Reconnect to your host", "Open Settings to choose the Mac that runs your sessions.")
            } else {
                heading("Send your first prompt",
                        "Click Vapor in the menu bar, type a prompt, and press \(VaporShortcut.dispatch.symbols).")
                if canUseExample {
                    feature(.terminal, "Try a question", "“\(Self.examplePrompt)”")
                    Button("Open as draft") {
                        guard canUseExample else { return }
                        store.dispatchPrompt = Self.examplePrompt
                        onFinish()
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                    .accessibilityIdentifier("vapor.onboarding.example")
                    .help("Review or edit the prompt before sending.")
                    .padding(.leading, 34)
                    .padding(.top, 8)
                    .padding(.bottom, 16)
                } else if !store.dispatchPrompt.isEmpty || !store.composerAttachments.isEmpty {
                    feature(.terminal, "Your draft is waiting", "Choose Open Vapor to keep writing where you left off.")
                        .padding(.bottom, 16)
                }
            }
            ShortcutSettingsSection(controller: shortcutController)
            VStack(alignment: .leading, spacing: 10) {
                feature(.window, "Find your sessions",
                        "In the menu bar panel, press \(VaporShortcut.openApp.symbols) to see every session in one window.")
                feature(.warning, "When a session needs you",
                        "It moves to the top. Click to read it in Vapor or Option-click to open its Rex pane.")
            }
            .padding(.top, 16)
        }
    }

    private func card<Actions: View>(done: Bool, title: String, detail: String,
                                     @ViewBuilder actions: () -> Actions) -> some View {
        OnboardingCard(done: done, title: title, detail: detail, actions: done ? nil : AnyView(actions()))
    }
}

/// One permission: why Vapor wants it, its live state, and the one button that moves it on.
struct PermissionRow: View {
    let kind: PermissionKind
    let permissions: PermissionCenter
    var store: PoolStore? = nil
    var onGranted: (() -> Void)? = nil

    var body: some View {
        let status = permissions.status(kind)
        let busy = permissions.requesting.contains(kind)
        OnboardingCard(
            done: status.isGranted,
            title: kind.isRecommended ? kind.title : "\(kind.title) · optional",
            detail: detail,
            trailing: AnyView(trailing(status, busy: busy))
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.permission.\(kind.rawValue)")
    }

    var detail: String {
        if kind == .loginItem, let issue = permissions.loginIssue { return issue }
        switch permissions.status(kind) {
        case .denied where kind == .microphone:
            return "\(kind.reason) If access is already on, quit Vapor and reopen it from Applications."
        case .denied: return "\(kind.reason) Turn on Vapor in System Settings."
        case .needsApproval: return "\(kind.reason) Approve Vapor in System Settings → Login Items."
        case .unavailable where kind == .automation && store?.managesProviderClients == true:
            if case .failed(let message) = store?.rexInstallPhase { return message }
            return "Install Rex.app to open a session’s pane with Option-click. You can allow access after installation."
        case .unavailable(let why): return "\(kind.reason) \(why)"
        default: return kind.reason
        }
    }

    @ViewBuilder
    private func trailing(_ status: PermissionStatus, busy: Bool) -> some View {
        if permissions.waiting(kind) {
            Text("Checking…").font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
        } else if status.isGranted {
            Text("Allowed")
                .font(VaporFont.regular(11))
                .foregroundStyle(VaporTheme.ok)
        } else if kind == .automation, case .unavailable = status {
            if let store, store.managesProviderClients {
                Button(store.rexInstallPhase.label) { store.installRex(requiringApplication: true) }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                    .disabled(store.rexInstallPhase.isRunning)
                    .accessibilityIdentifier("vapor.setup.permissionRex")
            } else {
                Button("Get Rex") { NSWorkspace.shared.open(RexDistribution.downloadPageURL) }
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                    .accessibilityLabel("Open the Rex download page")
                    .accessibilityIdentifier("vapor.permission.getRex")
            }
        } else if let label = status.actionLabel {
            Button(busy ? "Waiting…" : label) { permissions.request(kind, onGranted: onGranted) }
                .buttonStyle(VaporActionButtonStyle(variant: status.opensSettings ? .secondary : .inverted, compact: true))
                .disabled(busy)
        }
    }
}

struct OnboardingCard: View {
    let done: Bool
    let title: String
    let detail: String
    var actions: AnyView? = nil
    var trailing: AnyView? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle()
                    .strokeBorder(done ? VaporTheme.ok : VaporTheme.rule, lineWidth: 1)
                    .background(Circle().fill(done ? VaporTheme.ok.opacity(0.16) : .clear))
                if done {
                    VaporGlyphIcon(glyph: .check, size: 10).foregroundStyle(VaporTheme.ok)
                }
            }
            .frame(width: 18, height: 18)
            .padding(.top, 1)
            .animation(VaporMotion.animation(VaporMotion.micro, reduceMotion: reduceMotion), value: done)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(VaporFont.regular(13))
                    .foregroundStyle(done ? VaporTheme.inkMuted : VaporTheme.ink)
                if !done || trailing != nil {
                    Text(detail)
                        .font(VaporFont.reading(11.5))
                        .foregroundStyle(VaporTheme.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let actions {
                    HStack(spacing: 6) { actions }.padding(.top, 4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // Keep Allow and Open Settings at their intrinsic size as the explanation wraps.
            // spec[impl ui.button.effect]
            if let trailing { trailing.fixedSize().padding(.top, 1) }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(VaporTheme.fieldBg.opacity(done ? 0.4 : 1)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VaporTheme.ruleSubtle, lineWidth: 0.5))
    }
}
