// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

extension PoolStore {
    var installationHealth: LocalHealthContext? {
        LocalHealthContext.installation(mode: connectionMode, state: state, daemonHost: daemonFeatures?.host)
    }
}

/// Advanced settings mounts this control only on the selected local Mac.
// spec[impl health.development.local]
struct LocalHealthSection: View {
    var load: LocalHealthReader.Load = { arguments in
        try await CloudHostLinker.runInstalledCLI(arguments: arguments, input: Data(), endpoint: .defaultLocal, timeout: .seconds(5))
    }
    @State private var reader = LocalHealthReader()
    @State private var revision = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let report = reader.report {
                LocalMeasurementControls(enabled: report.development.enabled) { enabled in
                    Task { await reader.changeCapture(enabled, using: load) }
                }
            } else if reader.failed {
                Text(reader.changeUnconfirmed
                     ? "Vapor couldn’t confirm the change. Retry to read the setting without repeating the change."
                     : "Vapor couldn’t read the local measurement setting. Check the Vapor CLI on this Mac.")
                Button("Retry") {
                    reader.clear()
                    revision += 1
                }
                .buttonStyle(VaporActionButtonStyle(compact: true))
                .accessibilityIdentifier("vapor.health.retry")
            } else {
                Text(reader.changing ? "Updating local measurements…" : "Reading the local measurement setting…")
            }
        }
        .font(VaporFont.reading(12)).foregroundStyle(VaporTheme.inkMuted)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .task(id: revision) { await reader.read(.mac, using: load) }
        .onDisappear { reader.clear() }
    }
}

/// The control needs only the local setting. Reports stay with the CLI.
struct LocalMeasurementControls: View {
    let enabled: Bool
    let change: (Bool) -> Void
    @State private var confirmingStop = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(enabled ? "Local measurements on" : "Local measurements off")
                .font(VaporFont.regular(13)).foregroundStyle(VaporTheme.ink)
            if !enabled {
                Text("Agents can read timings and outcomes on this Mac. Approval timing starts with new sessions.")
                Text("Vapor keeps up to 8,192 entries and removes those older than seven days on each read or write.")
                Button("Turn on measurements") { change(true) }
                    .accessibilityIdentifier("vapor.health.enable")
            } else if confirmingStop {
                Text("Stop measuring and erase the development history for every build on this Mac? You can’t undo this.")
                HStack(spacing: 8) {
                    VaporActionLabel(.cancel).button { confirmingStop = false }
                        .accessibilityIdentifier("vapor.health.keep")
                    Button("Stop and erase") { change(false) }
                        .buttonStyle(VaporActionButtonStyle(variant: .destructive, compact: true))
                        .accessibilityIdentifier("vapor.health.erase")
                }
            } else {
                Button("Stop measurements…") { confirmingStop = true }
                    .accessibilityIdentifier("vapor.health.stop")
            }
        }
        .buttonStyle(VaporActionButtonStyle(compact: true))
        .font(VaporFont.reading(12)).foregroundStyle(VaporTheme.inkMuted)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
