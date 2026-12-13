// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporMacCore

/// Prompts with no session yet, kept in `pending-dispatches.json` beside the marks file so
/// that a relaunch for an update never loses one. Only the app as a person runs it is given a file: a
/// render, a journey, a test, and a diagnostics run keep their rows in memory.
///
/// The file is read once, when the store is made. Writes run off the main thread, in
/// order. Dispatch waits for its queue receipt before clearing the composer.
final class PendingDispatchStore: @unchecked Sendable {
    // Accessed only on queue. Tracking row identities keeps save receipts free of prompt text.
    private struct SavedRow: Hashable {
        let id: String
        let launchID: String?
        init(_ row: PendingDispatch) {
            id = row.id
            launchID = row.launchID
        }
    }
    private var savedIDs = Set<SavedRow>()
    private let needsDurability: Bool
    /// The rows the last run left behind, as they were written.
    let restored: [PendingDispatch]

    private let url: URL?
    /// Where an unreadable file, or one with unreadable rows, was copied.
    private let aside: URL?
    private let recorder: FlightRecorder?
    private let queue: DispatchQueue

    /// `url == nil` keeps everything in memory.
    init(url: URL?, recorder: FlightRecorder? = nil, target: DispatchQueue? = nil) {
        self.queue = DispatchQueue(label: "town.vapor.mac.pending-dispatches", qos: .utility, target: target)
        self.needsDurability = url != nil
        self.recorder = recorder
        self.aside = url.map(PendingDispatchFile.asideURL(for:))
        guard let url else {
            self.url = nil
            self.restored = []
            return
        }
        let (rows, outcome) = PendingDispatchFile.load(from: url)
        self.restored = rows
        self.savedIDs = Set(rows.map(SavedRow.init))
        // Only a file that could be neither read nor moved aside is left alone.
        self.url = outcome == .unusable ? nil : url
        switch outcome {
        case .setAside: recorder?.record(level: .warn, event: "pending_dispatches_unreadable", detail: "set_aside")
        case .unusable: recorder?.record(level: .warn, event: "pending_dispatches_unreadable", detail: "left_in_place")
        case .loadedPartly(let skipped):
            recorder?.record(level: .warn, event: "pending_dispatches_rows_skipped", detail: "skipped=\(skipped) copy=unreadable")
        case .missing, .loaded: break
        }
    }

    /// Removes the copy set aside. It can hold prompts sent through the relay, which go
    /// when the person signs out.
    func removeAside() {
        guard let aside else { return }
        queue.async { try? FileManager.default.removeItem(at: aside) }
    }

    /// The file for this run of the app: none for a render, a journey, or a test.
    static func appURL(arguments: [String] = CommandLine.arguments,
                       environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        PendingDispatchFile.location(arguments: arguments, environment: environment,
                                     isTesting: NSClassFromString("XCTestCase") != nil,
                                     defaultURL: { PendingDispatchFile.defaultURL() })
    }

    func save(_ rows: [PendingDispatch]) {
        guard let url else { return }
        queue.async { [self] in
            do {
                try PendingDispatchFile.save(rows, to: url)
                savedIDs = Set(rows.map(SavedRow.init))
            } catch {
                // The rows hold for this run; the next change writes again.
                recorder?.record(level: .error, event: "pending_dispatches_write_failed", detail: error.localizedDescription)
            }
        }
    }

    /// Join the queued write before handing an editable draft over to its dispatch row.
    func containsSavedRow(_ row: PendingDispatch) async -> Bool {
        guard needsDurability else { return true }
        let id = SavedRow(row)
        return await withCheckedContinuation { continuation in
            queue.async { [self] in continuation.resume(returning: savedIDs.contains(id)) }
        }
    }

    /// Returns once every write asked for so far is on disk.
    func flush() {
        queue.sync {}
    }
}
