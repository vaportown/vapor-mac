// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore

/// Work runs only while the person keeps this explicitly started operation open.
struct ComposerSearchPreparationView: View {
    let prepare: VaporComposerHistory.Prepare
    let finished: () -> Void
    @State private var running = false
    @State private var updated = 0
    @State private var status: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button(running ? "Pause preparation" : "Prepare local search") {
                if running { status = "Preparation paused." }
                else { updated = 0; status = nil }
                running.toggle()
            }
            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
            .help("Index imported prompts and summaries on this Mac. Closing history pauses after the current batch.")
            if running || status != nil {
                Text(running ? "Prepared \(updated) passages this time." : status ?? "")
                    .font(VaporFont.reading(12)).foregroundStyle(VaporTheme.inkMuted)
            }
        }
        .task(id: running) {
            guard running else { return }
            do {
                while !Task.isCancelled {
                    let batch = try await prepare()
                    try Task.checkCancellation()
                    switch batch {
                    case .embedded(let count):
                        updated += count
                        continue
                    case .current: status = "Local search is up to date."
                    case .modelUnavailable:
                        #if os(macOS)
                        status = "Open General in Vapor Settings to check Search by meaning, then retry."
                        #else
                        status = "The local search model is unavailable."
                        #endif
                    case .deferredPower: status = "Preparation needs external power with Low Power Mode off."
                    case .noIndex: status = "To add past prompts, open Prompt history on this Mac in General settings."
                    case .changed: status = "History changed while preparing. You can continue."
                    }
                    running = false
                    finished()
                    return
                }
            } catch {
                guard !Task.isCancelled else { return }
                status = "Preparation paused. You can try again."
                running = false
            }
        }
    }
}
