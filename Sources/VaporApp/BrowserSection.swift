// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

/// Vapor Browser's state, its open tabs and the ways to install, start and open it.
struct BrowserSection: View {
    @Bindable var store: PoolStore
    @State private var copiedBrowserInstall = false

    var body: some View {
        let visible = store.allowConnections && (store.isPopoverOpen || store.isMainWindowOpen)
        browserSection
            .task(id: visible) {
                guard visible else { return }
                // Opening either surface already requests the initial status.
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(15)) } catch { return }
                    if !store.isBusy { store.refreshBrowserStatus() }
                }
            }
    }

    // MARK: - Flat Vapor Browser Section

    private var browserSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            switch store.browserStatus {
            case .notInstalled:
                VaporSectionHeader("Vapor Browser")
                    .padding(.horizontal, VaporTheme.horizontalMargin)

                VStack(alignment: .leading, spacing: 10) {
                    Text("Agents can open pages here without using your personal browser.")
                        .font(VaporFont.regular(12))
                        .foregroundStyle(VaporTheme.inkMuted)

                    HStack(spacing: 8) {
                        Button("Install Vapor Browser") {
                            store.installVaporBrowser()
                        }
                        .buttonStyle(VaporActionButtonStyle(variant: .inverted, compact: true))
                        .accessibilityIdentifier("vapor.browser.install")

                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(LocalBrowserDiscovery.installCommand, forType: .string)
                            copiedBrowserInstall = true
                        } label: {
                            VaporGlyphIcon(glyph: copiedBrowserInstall ? .check : .copy, size: 12)
                        }
                        .buttonStyle(VaporToolButtonStyle(side: 22))
                        .help("Copy install command")
                        .accessibilityLabel("Copy install command")
                        .accessibilityIdentifier("vapor.browser.copyInstall")
                    }
                }
                .padding(.horizontal, VaporTheme.horizontalMargin)
                .padding(.vertical, 6)

            case .stopped:
                VaporSectionHeader("Vapor Browser", dotColor: VaporTheme.warn) {
                    Text("Stopped")
                        .font(VaporFont.regular(12))
                        .foregroundStyle(VaporTheme.warn)
                }
                .padding(.horizontal, VaporTheme.horizontalMargin)

                HStack(spacing: 8) {
                    Button("Start Vapor Browser") {
                        Task { await store.startBrowserDaemon() }
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: store.showsSetup ? .secondary : .inverted, compact: true))
                    .disabled(store.isBusy)
                    .accessibilityIdentifier("vapor.browser.start")
                }
                .padding(.horizontal, VaporTheme.horizontalMargin)
                .padding(.vertical, 6)

            case .running(let version, let tabs, _):
                VaporSectionHeader("Vapor Browser", dotColor: VaporTheme.ok) {
                    HStack(spacing: 8) {
                        Text("v\(version) · \(tabs.count) \(tabs.count == 1 ? "tab" : "tabs")")
                            .font(VaporFont.regular(10.5))
                            .monospacedDigit()
                            .foregroundStyle(VaporTheme.inkSubtle)

                        if tabs.count > 1 {
                            Button("Close all tabs") {
                                Task { await store.closeAllBrowserTabs() }
                            }
                            .buttonStyle(.plain)
                            .font(VaporFont.regular(11.5))
                            .foregroundStyle(VaporTheme.inkSubtle)
                            .disabled(store.isBusy)
                            .accessibilityIdentifier("vapor.browser.closeAll")
                        }
                    }
                }
                .padding(.horizontal, VaporTheme.horizontalMargin)

                if !tabs.isEmpty {
                    VStack(spacing: 2) {
                        ForEach(tabs.prefix(5)) { tab in
                            BrowserTabRowView(tab: tab, isBusy: store.isBusy, onShow: {
                                Task { await store.openVaporBrowser(tabId: tab.tabId) }
                            }) {
                                Task { await store.closeBrowserTab(tabId: tab.tabId) }
                            }
                        }

                        if tabs.count > 5 {
                            Text("+\(tabs.count - 5) more")
                                .font(VaporFont.regular(12))
                                .foregroundStyle(VaporTheme.inkMuted)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 8)
                                .padding(.top, 2)
                        }
                    }
                    .padding(.horizontal, 6)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.browser.card")
    }
}

private struct BrowserTabRowView: View {
    let tab: BrowserTab
    let isBusy: Bool
    let onShow: () -> Void
    let onClose: () -> Void
    @State private var isHovered = false

    var body: some View {
        let label = tab.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? tab.displayHost
            : tab.title
        let target = tab.profile.isEmpty ? label : "\(label) in \(tab.profile)"

        HStack(spacing: 8) {
            Button(action: onShow) {
                HStack(spacing: 8) {
                    Text(label)
                        .font(VaporFont.regular(12))
                        .foregroundStyle(VaporTheme.ink.opacity(0.92))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    if !tab.profile.isEmpty {
                        VaporMonoChip(text: tab.profile)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Show \(label) in Vapor Browser")
            .disabled(isBusy)
            .accessibilityLabel("Open browser tab \(target)")
            .accessibilityIdentifier("vapor.browser.showTab.\(tab.tabId)")

            // spec[impl ui.button.icon]
            VaporActionLabel(.close, at: .compactToolbar, target: "tab \(target)", hint: "Close tab")
                .toolButton(side: 22, iconSize: 12, perform: onClose)
                .disabled(isBusy)
                .accessibilityIdentifier("vapor.browser.closeTab.\(tab.tabId)")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isHovered ? VaporTheme.rowHover : Color.clear)
        )
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

/// Shrink-wraps its child when narrower than `maxWidth`, and caps + truncates at `maxWidth` when wider.
