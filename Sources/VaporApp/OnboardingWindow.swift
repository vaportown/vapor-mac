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

    func show(page: OnboardingPage = .welcome) {
        model.page = page
        let window = self.window ?? makeWindow()
        self.window = window
        PermissionCenter.shared.startWatching()  // Idempotent: a second show() adds nothing.
        store.refreshRexInstalled()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    func close() { window?.performClose(nil) }

    func windowWillClose(_ notification: Notification) {
        PermissionCenter.shared.stopWatching()
        // Closing counts as done: the person chose to skip, and Settings can reopen it.
        UserDefaults.standard.set(true, forKey: OnboardingPolicy.completedKey)
        window = nil
    }

    private func makeWindow() -> NSWindow {
        let size = NSSize(width: 640, height: 520)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .fullSizeContentView],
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
        window.contentView = hosting
        window.setContentSize(size)
        window.center()
        return window
    }
}

@MainActor
@Observable
final class OnboardingModel {
    var page: OnboardingPage = .welcome
}

struct OnboardingView: View {
    @Bindable var store: PoolStore
    @Bindable var model: OnboardingModel
    let permissions: PermissionCenter
    let onFinish: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            stepper
                .padding(.top, 34)
                .padding(.bottom, 18)
            Group {
                switch model.page {
                case .welcome: welcome
                case .install: install
                case .permissions: permissionsPage
                case .ready: ready
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(.horizontal, 44)
            .transition(.opacity)
            .id(model.page)
            footer
        }
        .frame(width: 640, height: 520)
        .background(VaporTheme.panelBg)
        .animation(.easeOut(duration: 0.18), value: model.page)
    }

    // MARK: - Chrome

    private var stepper: some View {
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
                    Rectangle().fill(VaporTheme.rule).frame(width: 22, height: 0.5)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Step \(model.page.rawValue + 1) of \(OnboardingPage.allCases.count): \(model.page.title)")
    }

    private var footer: some View {
        VStack(spacing: 0) {
            VaporHairline()
            HStack(spacing: 8) {
                if let previous = model.page.previous {
                    Button("Back") { model.page = previous }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary))
                        .keyboardShortcut(.leftArrow, modifiers: [.command])
                }
                Spacer()
                if model.page == .install || model.page == .permissions {
                    Button("Skip for now") { advance() }
                        .buttonStyle(.plain)
                        .font(VaporFont.regular(11))
                        .foregroundStyle(VaporTheme.inkMuted)
                        .padding(.trailing, 6)
                }
                Button(model.page == .ready ? "Open Vapor" : "Continue") { advance() }
                    .buttonStyle(VaporActionButtonStyle(variant: .inverted))
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("vapor.onboarding.continue")
            }
            .padding(.horizontal, 24)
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
                .foregroundStyle(VaporTheme.ink)
            Text(subtitle)
                .font(VaporFont.regular(12))
                .foregroundStyle(VaporTheme.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.bottom, 14)
    }

    // MARK: - Pages

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 56, height: 56)
                heading("Welcome to Vapor",
                        "Send a prompt from anywhere and Vapor runs it on the harness with the most room left.")
            }
            VStack(alignment: .leading, spacing: 12) {
                feature(.terminal, "Dispatch from any app",
                        "Press \((PanelShortcutController.shared.shownBinding?.chord ?? VaporShortcut.openPanel).symbols) and type. Each session opens in its own Rex pane.")
                feature(.pulse, "Every subscription in one pool",
                        "Claude, Codex, and Antigravity usage side by side, with sessions moved before a limit stops them.")
                feature(.warning, "Know when you’re needed",
                        "Sessions waiting on you rise to the top, and a notification tells you.")
            }
            .padding(.top, 8)
            Spacer()
            Text("Setup takes about a minute. Vapor never needs Accessibility, Input Monitoring, or Screen Recording.")
                .font(VaporFont.regular(11))
                .foregroundStyle(VaporTheme.inkSubtle)
                .padding(.bottom, 16)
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
                Text(detail).font(VaporFont.regular(11.5)).foregroundStyle(VaporTheme.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var install: some View {
        if let checklist = store.setupChecklist {
            localInstall(checklist)
        } else {
            heading("Host setup", "Open Vapor on the Mac running your agents to manage its service, Rex, and harnesses.")
        }
    }

    private func localInstall(_ checklist: SetupChecklist) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            heading("Install what Vapor runs on",
                    "Each step installs itself. Vapor checks every download before it runs anything.")
            VStack(spacing: 8) {
                card(done: checklist.serviceReady, title: checklist.serviceReady ? "Vapor service running" : "Vapor service",
                     detail: "vapord picks a harness for each prompt and watches every session.") {
                    if !store.usesManagedHostEndpoint {
                        Button("Reconnect") { store.reconnect() }
                            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                    } else if store.localDaemonPath != nil {
                        Button("Start Service") { Task { await store.startLocalDaemon() } }
                            .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                            .disabled(store.isBusy)
                    } else {
                        Button("Install in Terminal") { store.installLocalDaemon() }
                            .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                        Button("Recheck") { store.reconnect() }
                            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                    }
                }
                card(done: checklist.rexInstalled, title: rexTitle(installed: checklist.rexInstalled),
                     detail: rexDetail) {
                    Button(store.rexInstallPhase.label) { store.installRex() }
                        .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                        .disabled(store.rexInstallPhase.isRunning)
                    Button("Download Page") { store.openRexDownloadPage() }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                }
                card(done: checklist.isDone(.harness), title: checklist.harnesses.title,
                     detail: checklist.harnesses.detail) {
                    if checklist.harnesses.needsReview {
                        Button("Open Harnesses") { store.openMainWindow(pane: .pool) }
                            .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                            .accessibilityIdentifier("vapor.setup.reviewHarnesses")
                    } else if case .observed(enrolled: 0, ready: _) = checklist.harnesses {
                        Button(store.accountSyncOperation == nil ? "Find on This Mac" : "Looking…") {
                            Task { await store.importLocalAccounts() }
                        }
                        .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                        .disabled(store.accountSyncOperation != nil)
                    }
                }
            }
        }
    }

    private func rexTitle(installed: Bool) -> String {
        guard installed else { return "Rex" }
        if let url = store.rexAppURL, let version = RexInstaller.installedVersion(at: url) { return "Rex \(version) installed" }
        return "Rex installed"
    }

    private var rexDetail: String {
        if case .failed(let message) = store.rexInstallPhase { return message }
        return "The terminal each session runs in. Downloaded from Superlogical and signature-checked."
    }

    private var permissionsPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            heading("Allow what you want Vapor to do",
                    "macOS asks you for each one. Change your mind any time in Settings.")
            VStack(spacing: 8) {
                ForEach(PermissionKind.allCases, id: \.self) { kind in
                    PermissionRow(kind: kind, permissions: permissions) {
                        if kind == .notifications { store.notificationsEnabled = true }
                    }
                    .onChange(of: permissions.status(kind)) { _, status in
                        // Allowed in System Settings, or before Vapor asked: Vapor's own switch follows.
                        if kind == .notifications, status.isGranted { store.notificationsEnabled = true }
                    }
                }
            }
            Spacer()
            HStack(spacing: 6) {
                VaporGlyphIcon(glyph: .pass, size: 11).foregroundStyle(VaporTheme.ok)
                Text("No Accessibility, Input Monitoring, or Screen Recording access needed.")
                    .font(VaporFont.regular(11))
                    .foregroundStyle(VaporTheme.inkSubtle)
            }
            .padding(.bottom, 16)
        }
        .onAppear { permissions.refresh() }
    }

    private var ready: some View {
        VStack(alignment: .leading, spacing: 0) {
            heading("You’re set",
                    "Vapor lives in the menu bar. Open it from anywhere with your shortcut.")
            HStack(spacing: 14) {
                Text((PanelShortcutController.shared.shownBinding?.chord ?? VaporShortcut.openPanel).symbols)
                    .font(VaporFont.bold(26))
                    .foregroundStyle(VaporTheme.ink)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(VaporTheme.fieldBg))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(VaporTheme.rule, lineWidth: 0.5))
                VStack(alignment: .leading, spacing: 4) {
                    Text("Type a prompt, add @project if you like, and press \(VaporShortcut.dispatch.symbols).")
                        .font(VaporFont.regular(12)).foregroundStyle(VaporTheme.ink)
                    Text("Change the shortcut in Settings.")
                        .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
                }
            }
            .padding(.top, 6)
            VStack(alignment: .leading, spacing: 12) {
                feature(.warning, "Needs you comes first",
                        "A session waiting on an answer moves to the top. Click it to jump to its Rex pane.")
                feature(.window, "Every session in one window",
                        "Press \(VaporShortcut.openApp.symbols) in the panel to filter, read, and switch between sessions.")
                feature(.mic, "Speak instead of typing",
                        "Hold the dictation key in the prompt field. Speech is turned into text on this Mac.")
            }
            .padding(.top, 26)
            Spacer()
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
    var onGranted: (() -> Void)? = nil

    var body: some View {
        let status = permissions.status(kind)
        let busy = permissions.requesting.contains(kind)
        OnboardingCard(
            done: status.isGranted,
            title: kind.isRecommended ? kind.title : "\(kind.title) · optional",
            detail: detail(status),
            trailing: AnyView(trailing(status, busy: busy))
        )
        .accessibilityIdentifier("vapor.permission.\(kind.rawValue)")
    }

    private func detail(_ status: PermissionStatus) -> String {
        switch status {
        case .denied: return "Turned off. Switch Vapor on in System Settings, then come back."
        case .needsApproval: return "Approve Vapor in System Settings, Login Items."
        case .unavailable(let why): return "\(kind.reason) \(why)"
        default: return kind.reason
        }
    }

    @ViewBuilder
    private func trailing(_ status: PermissionStatus, busy: Bool) -> some View {
        if status.isGranted {
            Text("Allowed")
                .font(VaporFont.regular(11))
                .foregroundStyle(VaporTheme.ok)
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
            .animation(.spring(duration: 0.25), value: done)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(VaporFont.regular(13))
                    .foregroundStyle(done ? VaporTheme.inkMuted : VaporTheme.ink)
                if !done {
                    Text(detail)
                        .font(VaporFont.regular(11.5))
                        .foregroundStyle(VaporTheme.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let actions {
                    HStack(spacing: 6) { actions }.padding(.top, 4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let trailing { trailing.padding(.top, 1) }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(VaporTheme.fieldBg.opacity(done ? 0.4 : 1)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VaporTheme.ruleSubtle, lineWidth: 0.5))
    }
}
