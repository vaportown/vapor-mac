// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

struct PoolView: View {
    @Bindable var store: PoolStore
    let keepAwake: KeepAwakeController
    let overlayCoordinator: VaporOverlayCoordinator
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var homeScrollController = VaporScrollController()
    /// The first-run telemetry notice, once counted as seen, stays until the person closes it.
    @State private var keepsTelemetryNotice = false
    @State private var telemetryNoticeWindow = TelemetryNoticeWindow()

    private var showsTelemetryNotice: Bool { TelemetryController.shared.needsNotice || keepsTelemetryNotice }

    var body: some View {
        VStack(spacing: 0) {
            DispatchBar(store: store, overlayCoordinator: overlayCoordinator,
                        onCompose: { store.browsePromptHistory() })

            if LocalDaemonDiscovery.isTranslocatedOrDMG(bundlePath: Bundle.main.bundlePath) {
                banner(
                    glyph: .warning,
                    tint: VaporTheme.warn,
                    text: "Move Vapor.app to /Applications to enable updates, built-in helpers, and Launch at Login.",
                    primaryAction: VaporNoticeAction(label: "Reveal in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                    }
                )
            }

            if showsTelemetryNotice {
                banner(
                    glyph: .info,
                    tint: tintForNotice(.info),
                    text: TelemetryNoticeCopy.notice,
                    primaryAction: VaporNoticeAction(label: "OK") {
                        TelemetryController.shared.noticeShown()
                        keepsTelemetryNotice = false
                    },
                    secondaryAction: VaporNoticeAction(label: "Turn off") {
                        TelemetryController.shared.setEnabled(false)
                        keepsTelemetryNotice = false
                    }
                )
                .accessibilityIdentifier("vapor.telemetry.notice")
                .background(HostWindowReader { [telemetryNoticeWindow] in telemetryNoticeWindow.window = $0 })
                .task(id: [TelemetryController.shared.needsNotice, store.isPopoverOpen]) {
                    // Counted as seen after 10 s in the open, key, unoccluded panel, or when
                    // dismissed. Closing or covering the panel starts the count again.
                    guard TelemetryController.shared.needsNotice, store.isPopoverOpen else { return }
                    var seen: Duration = .zero
                    while seen < TelemetryNoticeVisibility.required {
                        try? await Task.sleep(for: TelemetryNoticeVisibility.step)
                        if Task.isCancelled { return }
                        let onScreen = TelemetryNoticeVisibility.isOnScreen(popoverOpen: store.isPopoverOpen,
                                                                            panel: telemetryNoticeWindow.window)
                        seen = TelemetryNoticeVisibility.advance(seen, onScreen: onScreen)
                    }
                    keepsTelemetryNotice = true
                    TelemetryController.shared.noticeShown()
                }
            }

            if store.state.subscriptionRequired {
                VaporUpgradeBanner(
                    message: CloudBillingStatus.upgradeMessage(for: store.cloudBilling),
                    upgradeURL: CloudBillingStatus.portalURL,
                    actionTitle: CloudBillingStatus.upgradeTitle(for: store.cloudBilling)
                ) {
                    store.openAccountPortal()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }

            if let notice = store.notice {
                banner(
                    glyph: glyphForNotice(notice.tone),
                    tint: tintForNotice(notice.tone),
                    text: notice.message,
                    primaryAction: notice.primaryAction,
                    secondaryAction: notice.secondaryAction
                ) {
                    store.dismissNotice()
                }
            }

            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

            bottomBar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(VaporTheme.panelBg)
        .modifier(MenuPromptHistoryChanges(store: store))
        .onChange(of: store.shouldFocusPrompt) { _, _ in
            focusPromptIfNeeded()
        }
        .onChange(of: isConnected) { _, _ in
            focusPromptIfNeeded()
        }
        .onAppear {
            store.refreshRexInstalled()
            focusPromptIfNeeded()
        }
    }

    // MARK: - Menu bar footer

    /// Keep app-wide controls available even when the host is offline.
    private var bottomBar: some View {
        VStack(spacing: 0) {
            VaporHairline()

            // spec[ref ui.surfaces.shared]
            let enabled = Binding(
                get: { keepAwake.isEnabled },
                set: { keepAwake.setEnabled($0) })
            let keepUnlocked = Binding(
                get: { keepAwake.isKeepUnlockedEnabled },
                set: { keepAwake.setKeepUnlockedEnabled($0) })
            HStack(spacing: 8) {
                Toggle(isOn: enabled) {
                    HStack(spacing: 6) {
                        Text("Keep awake")
                            .foregroundStyle(VaporTheme.ink)
                        if keepAwake.isUnavailable {
                            Text("Unavailable")
                                .foregroundStyle(VaporTheme.warn)
                        }
                    }
                    .font(VaporFont.regular(11))
                    .contentShape(Rectangle())
                    .onTapGesture { enabled.wrappedValue.toggle() }
                }
                .toggleStyle(VaporToggleStyle(expands: false))
                .accessibilityRepresentation {
                    let control = Toggle("Keep awake", isOn: enabled)
                        .accessibilityHint(keepAwake.help)
                        .accessibilityIdentifier("vapor.footer.keepAwake")
                    if keepAwake.isUnavailable {
                        control.accessibilityValue("On, unavailable")
                    } else {
                        control
                    }
                }
                .help(keepAwake.help)

                Spacer(minLength: 8)

                if keepAwake.isEnabled {
                    Toggle(isOn: keepUnlocked) {
                        HStack(spacing: 6) {
                            Text("Keep unlocked")
                                .foregroundStyle(VaporTheme.ink)
                            if keepAwake.isKeepUnlockedUnavailable {
                                Text("Unavailable")
                                    .foregroundStyle(VaporTheme.warn)
                            }
                        }
                        .font(VaporFont.regular(11))
                        .contentShape(Rectangle())
                        .onTapGesture { keepUnlocked.wrappedValue.toggle() }
                    }
                    .toggleStyle(VaporToggleStyle(expands: false))
                    .accessibilityRepresentation {
                        let control = Toggle("Keep unlocked", isOn: keepUnlocked)
                            .accessibilityHint(keepAwake.keepUnlockedHelp)
                            .accessibilityIdentifier("vapor.footer.keepUnlocked")
                        if keepAwake.isKeepUnlockedUnavailable {
                            control.accessibilityValue("On, unavailable")
                        } else {
                            control
                        }
                    }
                    .help(keepAwake.keepUnlockedHelp)
                    .transition(VaporMotion.inlineReveal(edge: .trailing, reduceMotion: reduceMotion))
                }
            }
            .padding(.horizontal, VaporTheme.horizontalMargin)
            .frame(height: VaporTheme.bottomBarHeight)
            .background(VaporTheme.footerBg)
            .clipped()
            .animation(VaporMotion.animation(VaporMotion.reveal, reduceMotion: reduceMotion), value: keepAwake.isEnabled)

            VaporHairline()
            HStack(spacing: 12) {
                // The way into the main window: every session with room to read it, and Settings.
                Button {
                    store.openMainWindow()
                } label: {
                    Text("Open App")
                        .font(VaporFont.regular(11))
                        .foregroundStyle(VaporTheme.ink)
                        .padding(.horizontal, 8)
                        .frame(height: 22)
                        .background(
                            RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                                .fill(VaporTheme.fieldBg)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                                .strokeBorder(VaporTheme.ruleSubtle, lineWidth: 0.5)
                        )
                        .fixedSize(horizontal: true, vertical: false)
                        .contentShape(RoundedRectangle(cornerRadius: 5.5, style: .continuous))
                }
                .buttonStyle(.plain)
                .help(VaporShortcut.openApp.labelling("Open the Vapor window, with every session and Settings"))
                .accessibilityLabel("Open Vapor window")
                .accessibilityIdentifier("vapor.main.open")

                Spacer(minLength: 0)

                if let note = store.slowDaemonNote {
                    // Nothing else in the panel says so. An offline daemon has its own page.
                    Text(note)
                        .font(VaporFont.regular(10.5))
                        .foregroundStyle(VaporTheme.warn)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .accessibilityIdentifier("vapor.footer.connection")
                } else if let panelShortcut {
                    VaporShortcutHint(panelShortcut, label: "Open from any app")
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Open Vapor from any app with \(panelShortcut.spoken)")
                        .accessibilityIdentifier("vapor.footer.shortcut")
                }
            }
            .padding(.horizontal, VaporTheme.horizontalMargin)
            .frame(height: VaporTheme.bottomBarHeight)
            .background(VaporTheme.footerBg)
        }
    }

    /// The shortcut that opens this panel from any app, as the person recorded it, or `nil`
    /// when it is off or macOS refused it.
    private var panelShortcut: KeyChord? {
        let state = PanelShortcutController.shared.state
        if state.failure != nil, state.active == nil { return nil }
        return state.shownBinding?.chord
    }

    private func focusPromptIfNeeded() {
        guard store.shouldFocusPrompt, isConnected else { return }
        store.promptFocusRequest &+= 1
        store.shouldFocusPrompt = false
    }

    // MARK: - Body Content

    @ViewBuilder
    private var content: some View {
        if !isConnected {
            DaemonRecoveryView(store: store)
        } else if store.browsingPromptHistory {
            VaporSmoothScrollView {
                ComposerHistoryHostView(store: store, menus: overlayCoordinator, close: { store.browsingPromptHistory = false })
                    .padding(.horizontal, VaporTheme.horizontalMargin).padding(.vertical, 10)
            }
        } else {
            homeContent
        }
    }

    // MARK: - Unified Home View (Work Summary -> Accounts & Usage -> Task Details -> Browser)

    private var homeContent: some View {
        let groups = TaskPresentation.groups(store.state.filteredTasks)

        return VaporSmoothScrollView(controller: homeScrollController) {
            VStack(alignment: .leading, spacing: 0) {
                if store.state.hosts.count > 1 {
                    hostFilterBar
                }
                // A new Mac's first steps: the service, Rex, then a harness.
                SetupSection(store: store)
                if let forms = store.notificationForms {
                    NeedsYouFormsButton(access: forms).id(Data(forms.host.utf8))
                        .padding(.horizontal, VaporTheme.horizontalMargin)
                }
                // Sessions come first: what needs the person, then what is running.
                TasksView(
                    store: store,
                    overlayCoordinator: overlayCoordinator,
                    sections: [.needsYou, .working, .ready]
                )

                if groups.activeCount > 0 || !store.visiblePendingDispatches.isEmpty {
                    VaporHairline()
                        .padding(.horizontal, VaporTheme.horizontalMargin)
                        .padding(.top, 8)
                }

                AccountsSection(store: store, overlayCoordinator: overlayCoordinator)

                VaporHairline()
                    .padding(.horizontal, VaporTheme.horizontalMargin)
                    .padding(.top, 8)

                BrowserSection(store: store)

                if !groups.done.isEmpty {
                    VaporHairline()
                        .padding(.horizontal, VaporTheme.horizontalMargin)
                        .padding(.top, 8)
                    TasksView(store: store, overlayCoordinator: overlayCoordinator, sections: [.done])
                }
            }
            .padding(.top, 2)
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task {
            // The prompt and list settle at different heights on first presentation.
            await Task.yield()
            if !Task.isCancelled { homeScrollController.scrollToTop(animated: false) }
        }
    }

    // MARK: - Compact Swiss-Grid Account Row

    private var hostFilterBar: some View {
        let selected = store.state.hosts.first { $0.hostId == store.state.selectedHostId }
        return HStack {
            VaporMenuTrigger(id: "hosts", coordinator: overlayCoordinator, minWidth: 180, maxWidth: 280,
                             alignment: .leading, accessibilityId: "vapor.hosts.select", items: {
                [VaporMenuItem(id: "hosts.all", title: "All Macs", isSelected: store.state.selectedHostId == nil,
                              action: { store.onNavigate?(.host(nil)) })] + store.state.hosts.map { host in
                    VaporMenuItem(id: "hosts.\(host.hostId)", title: host.name,
                                  dotColor: host.online ? VaporTheme.ok : VaporTheme.inactiveInk,
                                  isSelected: store.state.selectedHostId == host.hostId,
                                  action: { store.onNavigate?(.host(host.hostId)) })
                }
            }) { _, _ in
                HStack(spacing: 6) {
                    Image(systemName: "desktopcomputer")
                    Text(selected?.name ?? "All Macs")
                        .lineLimit(1)
                    VaporGlyphIcon(glyph: .chevronDown, size: 10)
                        .foregroundStyle(VaporTheme.inkMuted)
                }
                .font(VaporFont.regular(11.5))
                .foregroundStyle(VaporTheme.ink)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            Spacer(minLength: 8)
            Text("\(store.state.hosts.filter(\.online).count) online")
                .font(VaporFont.regular(11.5))
                .foregroundStyle(VaporTheme.inkMuted)
        }
        .padding(.horizontal, VaporTheme.horizontalMargin)
    }

    private func glyphForNotice(_ tone: VaporNoticeTone) -> VaporGlyph {
        switch tone {
        case .error: return .error
        case .warning: return .warning
        case .info: return .info
        case .success: return .pass
        }
    }

    private func tintForNotice(_ tone: VaporNoticeTone) -> Color {
        switch tone {
        case .error: return VaporTheme.err
        case .warning: return VaporTheme.warn
        case .info: return VaporTheme.rexBlue
        case .success: return VaporTheme.ok
        }
    }

    private func banner(
        glyph: VaporGlyph,
        tint: Color,
        text: String,
        primaryAction: VaporNoticeAction? = nil,
        secondaryAction: VaporNoticeAction? = nil,
        onDismiss: (() -> Void)? = nil
    ) -> some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 7) {
                    VaporGlyphIcon(glyph: glyph, size: 12)
                        .foregroundStyle(tint)
                        .padding(.top, 1)
                    Text(text)
                        .font(VaporFont.regular(11.5))
                        .foregroundStyle(VaporTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let onDismiss {
                        Button(action: onDismiss) {
                            VaporGlyphIcon(glyph: .close, size: 11)
                                .foregroundStyle(VaporTheme.inkMuted)
                        }
                        .buttonStyle(.plain)
                    }
                }

                if primaryAction != nil || secondaryAction != nil {
                    HStack(spacing: 6) {
                        if let primaryAction {
                            Button(primaryAction.label, action: primaryAction.perform)
                                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                        }
                        if let secondaryAction {
                            Button(secondaryAction.label, action: secondaryAction.perform)
                                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                        }
                    }
                    .padding(.leading, 19)
                }
            }
            .padding(.horizontal, VaporTheme.horizontalMargin)
            .padding(.vertical, 7)
            .background(tint.opacity(0.11))

            VaporHairline(subtle: true)
        }
    }

    // MARK: - Helpers

    private var isConnected: Bool { store.isConnected }
}

struct MenuPromptHistoryChanges: ViewModifier {
    let store: PoolStore

    func body(content: Content) -> some View {
        content
            .onChange(of: store.dispatchPrompt) { _, text in
                if !text.isEmpty { store.browsingPromptHistory = true }
            }
    }
}
