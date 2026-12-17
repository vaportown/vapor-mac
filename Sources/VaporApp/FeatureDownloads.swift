// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation
import VaporML

/// Welcome and General observe the same downloads. Closing either view leaves them running.
/// spec[impl settings.local-models.hidden] spec[impl settings.local-models.dictation-kept]
@MainActor @Observable
final class FeatureDownloads {
    enum Feature: String, CaseIterable, Sendable {
        case dictation = "parakeet-ultra"
        case quietSpeech = "silero-vad"
        case names = "parakeet-keywords"
        case meaning = "embeddinggemma-2"

        var automatic: Bool { self == .quietSpeech || self == .names }
        var pauseKey: String { "vapor.setup.paused.\(rawValue)" }
    }

    enum Phase: Sendable, Equatable {
        case available, installed, downloading(UUID, Int), stopping, cancelled, deferred, failed(String)
    }

    struct Item: Identifiable, Sendable, Equatable {
        let id: Feature
        let bytes: Int64
        var phase: Phase
        var needsRepair = false
    }

    typealias Read = @MainActor () async throws -> [Item]
    typealias Fetch = @MainActor (Item, Bool, @escaping @Sendable (Int64) -> Void) async throws -> Void

    private let read: Read
    private let fetch: Fetch
    private let preferences: UserDefaults?
    private(set) var items: [Item] = []
    private(set) var readFailed = false
    private(set) var started = false
    @ObservationIgnored private(set) var inspection: Task<Void, Never>?
    @ObservationIgnored private(set) var jobs: [Feature: Task<Void, Never>] = [:]
    @ObservationIgnored private var remaining: Int64 = 0
    @ObservationIgnored private var refreshPending = false

    convenience init() {
        self.init(read: { try await Self.inventory() }, fetch: { item, automatic, report in
            try await Self.install(item, automatic: automatic, report: report)
        }, preferences: .standard)
    }

    init(read: @escaping Read, fetch: @escaping Fetch, preferences: UserDefaults? = nil) {
        self.read = read
        self.fetch = fetch
        self.preferences = preferences
    }

    /// The app starts this only on a person's launch. A view, test, or snapshot can't start it.
    func start(automatic: Bool) {
        guard !started, items.isEmpty else { return }
        started = true
        remaining = automatic ? LocalModelDownload.automaticByteLimit : 0
        refresh()
    }

    func refresh() {
        guard started, inspection == nil else { return }
        guard jobs.isEmpty else { refreshPending = true; return }
        refreshPending = false
        inspection = Task(priority: .utility) { [weak self, read] in
            do {
                let result = try await read()
                guard let self, !Task.isCancelled else { return }
                inspection = nil
                readFailed = false
                let previous = items
                items = result.map { item in
                    // Keep a cancellation or an actionable failure until the person retries
                    // or another installer publishes the same files.
                    guard item.phase == .available,
                          let old = previous.first(where: { $0.id == item.id && $0.bytes == item.bytes }),
                          old.needsRepair == item.needsRepair, old.phase != .installed else { return item }
                    return old
                }
                for item in items where item.id.automatic && !item.needsRepair && item.phase == .available
                        && item.bytes > 0 && item.bytes <= remaining {
                    guard preferences?.bool(forKey: item.id.pauseKey) != true else { continue }
                    remaining -= item.bytes
                    begin(item, automatic: true)
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                inspection = nil
                readFailed = true
            }
        }
    }

    func download(_ id: Feature) {
        guard started, let item = items.first(where: { $0.id == id }),
              item.phase != .installed, item.bytes > 0, jobs[id] == nil else { return }
        inspection?.cancel()
        inspection = nil
        begin(item, automatic: false)
    }

    func cancel(_ id: Feature) {
        guard let job = jobs[id] else { return }
        if id.automatic { preferences?.set(true, forKey: id.pauseKey) }
        update(id, .stopping)
        job.cancel()
    }

    private func update(_ id: Feature, _ phase: Phase) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].phase = phase
        if phase == .installed { items[index].needsRepair = false }
    }

    private func begin(_ item: Item, automatic: Bool) {
        let id = item.id
        let token = UUID()
        update(id, .downloading(token, 0))
        let report: @Sendable (Int64) -> Void = { [weak self] bytes in
            Task { @MainActor in
                guard let self, let current = self.items.first(where: { $0.id == id }),
                      case let .downloading(active, last) = current.phase, active == token else { return }
                let percent = Int(100 * Double(min(max(0, bytes), item.bytes)) / Double(item.bytes))
                if percent > last { self.update(id, .downloading(token, percent)) }
            }
        }
        jobs[id] = Task(priority: automatic ? .utility : .userInitiated) { [weak self, fetch] in
            let phase: Phase
            do {
                try Task.checkCancellation()
                try await fetch(item, automatic, report)
                // Publication may have finished before the cancellation arrived.
                phase = .installed
            } catch {
                phase = Task.isCancelled ? .cancelled : Self.failure(error, automatic: automatic)
            }
            guard let self else { return }
            jobs[id] = nil
            update(id, phase)
            if phase == .installed, id.automatic { preferences?.removeObject(forKey: id.pauseKey) }
            // A second installer, a late cancellation, or installing the fallback
            // while search downloads can change the files that belong in this list.
            if refreshPending || phase == .cancelled || (id == .dictation && phase == .installed) { refresh() }
        }
    }

    static func failure(_ error: Error, automatic: Bool) -> Phase {
        if let url = error as? URLError {
            if automatic, url.networkUnavailableReason != nil { return .deferred }
            if url.code == .timedOut { return .failed("The download timed out. Try again on a faster connection.") }
            return .failed("The download stopped. Check your connection and retry.")
        }
        if (error as? CocoaError)?.code == .fileWriteOutOfSpace || (error as? POSIXError)?.code == .ENOSPC {
            return .failed("This Mac is out of space. Free some space and retry.")
        }
        if error is ModelStoreError {
            return .failed("Vapor couldn’t verify the files. Check for an app update and retry.")
        }
        return .failed("Vapor couldn’t save the files. Check folder permissions and retry.")
    }

    /// Dictation ships with the app. Offer the large fallback only when needed,
    /// and the English name helper only when the recognizer that uses it is present.
    nonisolated static func relevant(_ files: [Item], speechAvailable: Bool) -> [Item] {
        let parakeet = files.contains { $0.id == .dictation && $0.phase == .installed }
        return files.filter { file in
            switch file.id {
            case .dictation: file.needsRepair || (!speechAvailable && !parakeet)
            case .quietSpeech: speechAvailable || parakeet
            case .names: parakeet
            case .meaning: true
            }
        }
    }

    @concurrent private static func inventory() async throws -> [Item] {
        let models = try LocalModelDownload.inventory(checking: Set(Feature.allCases.map(\.rawValue)))
        let files = try Feature.allCases.map { id in
            guard let model = models.first(where: { $0.id == id.rawValue }), model.bytes > 0 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return Item(id: id, bytes: model.bytes, phase: model.installed ? .installed : .available,
                        needsRepair: model.needsRepair)
        }
        return relevant(files, speechAvailable: NativeSpeechBackend.isAvailable())
    }

    @concurrent private static func install(_ item: Item, automatic: Bool,
                                             report: @escaping @Sendable (Int64) -> Void) async throws {
        guard let model = try LocalModelDownload.inventory(checking: [item.id.rawValue]).first(where: { $0.id == item.id.rawValue }),
              model.bytes == item.bytes else { throw CocoaError(.fileReadCorruptFile) }
        if model.installed { return }
        guard item.needsRepair == model.needsRepair else { throw ModelStoreError.unavailable("Check the files again.") }
        try await model.install(automatically: automatic, progress: report)
    }

    /// Offscreen checkpoints use inert rows, even if a control is pressed during a replay.
    enum Example { case available, downloading, interrupted, installed, damaged }
    func showExample(_ example: Example) {
        guard !started else { return }
        let phase: Phase = switch example {
        case .available, .damaged: .available
        case .downloading: .downloading(UUID(), 42)
        case .interrupted: Self.failure(URLError(.networkConnectionLost), automatic: false)
        case .installed: .installed
        }
        items = [.init(id: .quietSpeech, bytes: 1_066_972, phase: .installed),
                 .init(id: .meaning, bytes: 1_130_721_704, phase: phase, needsRepair: example == .damaged)]
    }
}
