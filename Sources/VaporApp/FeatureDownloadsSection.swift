// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporUI

struct FeatureDownloadsSection: View {
    let downloads: FeatureDownloads

    var body: some View {
        if downloads.started || !downloads.items.isEmpty {
            VStack(alignment: .leading, spacing: 9) {
                VaporSectionHeader("Optional downloads")
                if downloads.readFailed {
                    detail("Vapor couldn’t check the files on this Mac.", warning: true)
                    Button("Check again") { downloads.refresh() }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                        .accessibilityIdentifier("vapor.setup.checkDownloads")
                } else if downloads.items.isEmpty {
                    detail("Checking files on this Mac.")
                }
                if downloads.items.contains(where: { item in
                    if case .downloading = item.phase { return item.id.automatic }
                    return false
                }) {
                    detail("Small speech helpers download automatically on unmetered connections. Cancel to stop automatic retries.")
                }
                ForEach(downloads.items) { item in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text(item.id.title)
                                .font(VaporFont.regular(12))
                                .foregroundStyle(VaporTheme.ink)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                            action(item).fixedSize()
                        }
                        switch item.phase {
                        case .failed(let message):
                            detail(item.id.automatic ? "\(message) Dictation works without this download." : message, warning: true)
                        case .deferred: detail("Vapor skipped this download to save data. Choose Download or reopen Vapor on an unmetered connection with Low Data Mode off.")
                        case .downloading(_, let percent):
                            detail(percent == 100 ? "Verifying the files." : "Downloading \(item.size) · \(percent)%")
                                .monospacedDigit()
                        case .stopping: detail("Stopping the download.")
                        case .cancelled: detail("Download cancelled. You can try again at any time.")
                        case .available where item.needsRepair:
                            detail("Some files are missing or damaged. Repair downloads a verified copy and keeps the old files.", warning: true)
                        case .available, .installed: detail(item.guidance)
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("vapor.setup.download.\(item.id)")
                }
            }
            .onAppear { downloads.refresh() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                downloads.refresh()
            }
        }
    }

    private func detail(_ message: String, warning: Bool = false) -> some View {
        Text(message)
            .font(VaporFont.reading(11.5))
            .foregroundStyle(warning ? VaporTheme.warn : VaporTheme.inkMuted)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func action(_ item: FeatureDownloads.Item) -> some View {
        switch item.phase {
        case .installed:
            Text("Installed").font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
        case .downloading, .stopping:
            Button("Cancel") { downloads.cancel(item.id) }
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                .disabled(item.phase == .stopping)
                .accessibilityLabel("Cancel download for \(item.id.title)")
                .accessibilityIdentifier("vapor.setup.cancelDownload.\(item.id)")
        default:
            let label = item.button
            Button(label) { downloads.download(item.id) }
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                .accessibilityLabel("\(label) for \(item.id.title)")
                .accessibilityIdentifier("vapor.setup.startDownload.\(item.id)")
        }
    }
}

private extension FeatureDownloads.Feature {
    var title: String {
        switch self {
        case .dictation: "Dictation on this Mac"
        case .quietSpeech: "Quiet speech detection"
        case .names: "Project and speaker names"
        case .meaning: "Search by meaning"
        }
    }
}

private extension FeatureDownloads.Item {
    var size: String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    var button: String {
        if needsRepair { return "Repair \(size)" }
        if case .failed = phase { return "Retry \(size)" }
        return "Download \(size)"
    }

    var guidance: String {
        switch id {
        case .dictation: "Turn speech into text on this Mac, even offline."
        case .quietSpeech where phase == .installed: "Dictation can pick up quieter voices, even offline."
        case .quietSpeech: "Dictation works offline. Download to help it detect quieter voices."
        case .names: "Recognize project and speaker names in English dictation."
        case .meaning where phase == .installed:
            "With the service on this Mac connected, open Recent prompts, turn on Include similar wording, and choose Prepare local search."
        case .meaning:
            "Find related prompts and group open sessions by topic on this Mac. Text search works without this download."
        }
    }
}
