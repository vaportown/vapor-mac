// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporUI
import VisionKit

@available(iOS 26, *)
struct IOSTabSheet: View {
    let session: IOSTabSession
    let hostName: String
    let online: Bool
    @Environment(\.scenePhase) private var scene
    @Environment(\.verticalSizeClass) private var verticalSize
    @Environment(\.isSceneCaptured) private var captured
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingForget = false
    @State private var local = false

    var body: some View {
        VStack(spacing: 0) {
            if captured {
                header
                instruction("Stop screen recording or mirroring before opening a shared tab.")
                    .padding(IOSMetric.gutter)
                Spacer()
            } else if let image = session.image, online, scene == .active {
                controls(image)
            } else {
                header
                switch session.phase {
                case .setup, .unavailable: setup
                case .scanning: scanner
                case .opening, .pairing, .sharing, .stopping:
                    Spacer()
                    ProgressView().tint(VaporTheme.ink)
                    Text(busyLabel).font(IOSType.body).padding()
                    Spacer()
                }
            }
        }
        .foregroundStyle(VaporTheme.ink)
        .background(VaporTheme.panelBg)
        .privacySensitive()
        .interactiveDismissDisabled()
        .onChange(of: scene, initial: true) { _, phase in
            session.scene(active: phase == .active, background: phase == .background)
        }
        .onChange(of: captured) { _, value in if value { session.cancel() } }
        .onChange(of: online) { _, value in if !value { session.cancel() } }
        .onDisappear { session.cancel() }
    }

    private var header: some View {
        IOSSheetHeader(title: "Vapor Browser", cancelTitle: session.phase == .scanning ? "Cancel" : "Close", onCancel: {
            let scanning = session.phase == .scanning
            session.cancel()
            if !scanning { dismiss() }
        }) { EmptyView() }
    }

    private var busyLabel: String {
        switch session.phase {
        case .pairing: "Pairing with \(hostName)…"
        case .stopping: "Stopping…"
        default: "Opening the shared tab on \(hostName)…"
        }
    }

    private func instruction(_ text: String) -> some View {
        Text(verbatim: text)
            .font(IOSType.reading)
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(VaporTheme.inkMuted)
    }

    private var setup: some View {
        VaporSmoothScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Label(session.linked ? "Paired with \(hostName)" : hostName, systemImage: "desktopcomputer")
                    .font(IOSType.headline)
                    .accessibilityAddTraits(.isHeader)
                if confirmingForget {
                    instruction("You’ll need a new code to open another tab. Your other connections to this Mac will stay in place.")
                    Button("Forget browser pairing") { session.forget(); confirmingForget = false }
                        .buttonStyle(.ios(.destructive, fill: true))
                    Button("Cancel") { confirmingForget = false }.buttonStyle(.ios(.secondary, fill: true))
                } else {
                    if !online {
                        instruction("Reconnect this Mac before pairing or opening a shared tab.")
                    } else if let message = session.message {
                        instruction(message)
                    } else if session.linked {
                        instruction("On your Mac, choose Share tab in the Vapor Browser handoff window.")
                    } else {
                        instruction("On your Mac, choose iPhone in the Vapor Browser handoff window. Scan the code that appears there.")
                    }
                    if online, session.phase == .setup {
                        if session.linked {
                            instruction("Tap and scroll on this iPhone. Use your Mac to type.")
                            Toggle("Local screen updates", isOn: $local)
                                .font(IOSType.body)
                                .toggleStyle(VaporToggleStyle())
                                .allowsHitTesting(false)
                                .frame(minHeight: IOSMetric.touch)
                                .contentShape(Rectangle())
                                .onTapGesture { local.toggle() }
                                .accessibilityRepresentation { Toggle("Local screen updates", isOn: $local) }
                                .accessibilityIdentifier("ios.browser.local")
                            if local {
                                instruction("Allow local network access for faster updates from your Mac. Cloud Relay carries controls and delivers screen updates if the local connection is unavailable.")
                            }
                            Button("Open shared tab") { session.open(local: local) }
                                .buttonStyle(.ios(.primary, fill: true))
                                .accessibilityIdentifier("ios.browser.open")
                        } else {
                            Button("Scan pairing code") {
                                session.scan()
                                if !DataScannerViewController.isSupported { session.cameraFailed() }
                            }
                            .buttonStyle(.ios(.primary, fill: true))
                            .accessibilityIdentifier("ios.browser.scan")
                        }
                    }
                    if session.linked || session.phase == .unavailable {
                        Button("Forget browser pairing") { confirmingForget = true }
                            .buttonStyle(.ios(.ghost, fill: true))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(IOSMetric.gutter)
        }
    }

    private var scanner: some View {
        VStack(alignment: .leading, spacing: 12) {
            instruction("Tap the code you see in Vapor Browser on \(hostName). Only scan a code you requested yourself.")
            IOSTabScanner(scanned: session.scanned, unavailable: session.cameraFailed)
                .clipShape(RoundedRectangle(cornerRadius: IOSMetric.groupRadius))
                .accessibilityLabel("Scan the pairing code on your Mac")
        }
        .padding(IOSMetric.gutter)
    }

    private func controls(_ image: IOSTabImage) -> some View {
        let compact = verticalSize == .compact && image.origin.utf8.count <= 40
        return VStack(spacing: 0) {
            HStack(spacing: 4) {
                Button("Stop sharing") { session.stop() }
                    .buttonStyle(.ios(.ghost))
                    .accessibilityIdentifier("ios.browser.stop")
                    .accessibilityHint("Leaves the handoff open on your Mac.")
                if compact {
                    address(image).padding(.horizontal, 8)
                } else {
                    Spacer(minLength: 0)
                }
                if session.confirming == nil {
                    Button("Return to agent") { session.reviewReturn() }
                        .buttonStyle(.ios(.primary))
                        .disabled(!session.canInteract)
                        .accessibilityIdentifier("ios.browser.reviewReturn")
                }
            }
            .padding(.horizontal, 8)
            .frame(minHeight: IOSMetric.headerHeight)
            if !compact {
                address(image)
                    .padding(.horizontal, IOSMetric.gutter)
                    .padding(.bottom, 8)
            }
            VaporHairline()
            if session.confirming != nil {
                let layout = compact ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
                layout {
                    instruction("Return this tab to the agent and stop sharing it with this iPhone?")
                    HStack {
                        Button("Cancel") { session.cancelReturn() }.buttonStyle(.ios(.secondary, fill: !compact))
                        Button("Return to agent") { session.returnToAgent() }
                            .buttonStyle(.ios(.primary, fill: !compact))
                            .accessibilityIdentifier("ios.browser.return")
                    }
                    .fixedSize(horizontal: compact, vertical: false)
                }
                .padding(.horizontal, IOSMetric.gutter)
                .padding(.vertical, compact ? 4 : IOSMetric.gutter)
            } else if let message = session.message {
                Text(message).font(IOSType.caption).foregroundStyle(VaporTheme.inkMuted).padding(8)
            }
            IOSTabCanvas(session: session, image: image)
        }
    }

    private func address(_ image: IOSTabImage) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: "Shared by \(hostName)").font(IOSType.meta).foregroundStyle(VaporTheme.inkMuted).lineLimit(1)
            if session.requestedLocal {
                Text(session.localUpdates ? "Local screen updates" : "Screen updates via Cloud Relay")
                    .font(IOSType.meta).foregroundStyle(VaporTheme.inkMuted)
                    .accessibilityIdentifier("ios.browser.delivery")
            }
            Text(verbatim: image.origin).font(IOSType.bodyBold).textSelection(.disabled)
                .accessibilityLabel("Page origin, " + image.origin)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
