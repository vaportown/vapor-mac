// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporUI

/// The person runs the command in a project they choose. Opening setup
/// never probes a client, signs in, or sends the current draft.
struct OpenCodeSetup: View {
    let store: PoolStore
    var write: (String) -> Bool = { command in
        let board = NSPasteboard.general
        board.clearContents()
        return board.setString(command, forType: .string)
    }

    // spec[ref routing.filter.extra-billing]
    // Use an explicit source even for the local path. Older clients
    // supported only OpenRouter when invoked without an argument.
    private enum Source: String {
        case local, paid

        var command: String {
            switch self {
            case .local: "vapor opencode --local"
            case .paid: "vapor opencode --auto"
            }
        }
        var label: String {
            switch self {
            case .local: "Ollama on this Mac"
            case .paid: "OpenRouter · billed separately"
            }
        }
    }

    @State private var result: (source: Source, copied: Bool)?

    private var instructions: String {
        guard let result else {
            return "Copy a command to run in your project folder with Vapor CLI 0.7.79 or later."
        }
        if result.copied { return "Copied. Run this in your project folder\n\(result.source.command)" }
        return "Copy failed. In your project folder, type\n\(result.source.command)"
    }

    var body: some View {
        if store.usesManagedHostEndpoint {
            VStack(alignment: .leading, spacing: 5) {
                Text("Use OpenCode in Terminal")
                    .font(VaporFont.regular(13)).foregroundStyle(VaporTheme.ink)
                Text(instructions)
                    .font(VaporFont.reading(11.5))
                    .foregroundStyle(result?.copied == false ? VaporTheme.warn : VaporTheme.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { sources }.fixedSize()
                    VStack(alignment: .leading, spacing: 6) { sources }
                }
            }
            .accessibilityElement(children: .contain)
            .onDisappear { result = nil }
        }
    }

    @ViewBuilder private var sources: some View {
        copyButton(.local)
        copyButton(.paid)
    }

    // spec[impl ui.button.effect]
    private func copyButton(_ source: Source) -> some View {
        let copied = result?.source == source && result?.copied == true
        return Button {
            guard store.usesManagedHostEndpoint else { return }
            result = (source, write(source.command))
        } label: {
            HStack(spacing: 5) {
                VaporGlyphIcon(glyph: copied ? .check : .copy, size: 12)
                Text(source.label)
            }
        }
        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
        .accessibilityLabel("Copy command for \(source.label)")
        .accessibilityValue(copied ? "Copied" : source.command)
        .accessibilityIdentifier("vapor.opencode.\(source.rawValue)")
        .help("Copy \(source.command)")
    }
}
