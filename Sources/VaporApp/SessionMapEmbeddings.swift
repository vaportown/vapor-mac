// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CryptoKit
import Foundation
import VaporMacCore
import VaporML

/// One local grid visit. Recheck the summaries even when the session IDs and turn numbers
/// match, since a correction or withdrawal can change the text under the same IDs.
// spec[impl search.vector.local] spec[impl summary.reader.recovery]
actor SessionMapEmbeddings {
    typealias Generation = @Sendable () async throws -> String?
    typealias Read = @Sendable (SessionSummaryRequest) async throws -> Data
    typealias Embed = @Sendable (MLEmbedRequest) async throws -> MLEmbedResponse
    typealias Observe = @MainActor @Sendable (SessionSummaryRequest, [SessionSummary]) -> Void

    private let authorize: @MainActor @Sendable () throws -> Void
    private let generation: Generation
    private let read: Read
    private let embed: Embed
    private let observe: Observe
    private let lowPower: @Sendable () -> Bool

    private struct Key: Equatable {
        let host: String
        let selection: SessionSummaryRequest.Selection
        let generation: String
        let digest: SHA256.Digest
    }

    private struct Document {
        let id: String
        let key: Key
        let inputs: [String]
    }

    private struct Visit: Sendable {
        let revision: UInt
        let isCurrent: @MainActor @Sendable () -> Bool
    }

    private typealias Cache = [String: (key: Key, vector: [Float])]
    private var cache: Cache = [:]
    private var revision: UInt = 0

    init(authorize: @escaping @MainActor @Sendable () throws -> Void = { try CloudHostLinker.requirePerson() },
         generation: @escaping Generation = { try await LocalLLMRouter.shared.backgroundEmbeddingGeneration() },
         read: @escaping Read = { try await SessionSummaryCache.readBatch($0) },
         embed: @escaping Embed = { try await LocalLLMRouter.shared.embedInBackground($0) },
         lowPower: @escaping @Sendable () -> Bool = { false },
         observe: @escaping Observe = { _, _ in }) {
        self.authorize = authorize
        self.generation = generation
        self.read = read
        self.embed = embed
        self.lowPower = lowPower
        self.observe = observe
    }

    private func check(_ visit: Visit) throws {
        try Task.checkCancellation()
        guard visit.revision == revision else { throw CancellationError() }
    }

    private func checkAccess(_ visit: Visit) async throws {
        try check(visit)
        try await MainActor.run { [authorize] in
            try authorize()
            guard visit.isCurrent() else { throw CancellationError() }
        }
        try check(visit)
    }

    func vectors(for tasks: [TaskRecord], features: DaemonFeatures?,
                 isCurrent: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> [String: [Float]] {
        try await snapshot(for: tasks, features: features, isCurrent: isCurrent).vectors
    }

    struct Snapshot: Sendable {
        let vectors: [String: [Float]]
        let documents: [String: SessionTopicNames.Document]
    }

    // spec[impl session.grid.private] spec[impl session.grid.topics]
    // Build the names from the same authorized read as the vectors. Keep
    // neither the phrases nor the summaries in the embedding cache.
    func snapshot(for tasks: [TaskRecord], features: DaemonFeatures?,
                  isCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> Snapshot {
        try Task.checkCancellation()
        revision &+= 1
        let visit = Visit(revision: revision, isCurrent: isCurrent)
        do {
            var labels: [String: SessionTopicNames.Document] = [:]
            let next = try await refresh(tasks, features: features, visit: visit, labels: &labels)
            try check(visit)
            cache = next
            return Snapshot(vectors: next.mapValues { $0.vector }, documents: labels)
        } catch LocalLLMRouter.BackgroundEmbeddingError.busy {
            // A reserved GPU slot changes no permissions. Keep the last complete
            // cache for the retry, which checks access and rereads every digest.
            throw LocalLLMRouter.BackgroundEmbeddingError.busy
        } catch {
            // A superseded refresh can leave the last completed cache for its successor.
            // Refused access or a failed read invalidates that cache.
            if visit.revision == revision, !(error is CancellationError) { cache = [:] }
            throw error
        }
    }

    private func refresh(_ tasks: [TaskRecord], features: DaemonFeatures?, visit: Visit,
                         labels: inout [String: SessionTopicNames.Document]) async throws -> Cache {
        let host = features?.host ?? ""
        let local = tasks.prefix(SessionMap.embeddingLimit).filter {
            $0.state.isActive && SessionSummaryRequest.Selection($0, host: host) != nil
        }
        guard !local.isEmpty, Set(local.map(\.id)).count == local.count else { return [:] }
        try await checkAccess(visit)
        let installed = try await generation()
        try check(visit)
        guard let installed, !installed.isEmpty else { return [:] }

        var next: Cache = [:]
        for start in stride(from: 0, to: local.count, by: SessionSummaryRequest.limit) {
            let batch = Array(local[start...].prefix(SessionSummaryRequest.limit))
            let summaries = try await documents(for: batch, features: features, visit: visit)
            try check(visit)
            var pending: [Document] = []
            for task in batch {
                guard let selection = SessionSummaryRequest.Selection(task, host: host) else { continue }
                let title = Self.label(task.title)
                let project = Self.label((task.project as NSString).lastPathComponent)
                let fallback = [title, project].filter { !$0.isEmpty }.joined(separator: " ")
                let inputs = summaries[selection] ?? (fallback.isEmpty ? [] : [fallback])
                guard !inputs.isEmpty else { continue }
                let key = Key(host: host, selection: selection, generation: installed,
                              digest: SHA256.hash(data: try JSONEncoder().encode(inputs)))
                let id = task.hostIdentity
                // The vector fallback can use a basename. A displayed label
                // must reject paths and URLs before splitting them into words.
                labels[id] = .init(title: title, project: Self.label(task.project), inputs: summaries[selection] ?? [])
                if let hit = cache[id], hit.key == key {
                    next[id] = hit
                } else {
                    pending.append(Document(id: id, key: key, inputs: inputs))
                }
            }
            // spec[impl session.grid.foreground]
            // Recheck access and power between GPU requests. A session contributes at
            // most two inputs. A foreground model can take the next slot after each group.
            var index = 0
            while index < pending.count {
                try await checkAccess(visit)
                let group = pending[index...].prefix(lowPower() ? 2 : 4)
                index += group.count
                let inputs = group.flatMap { $0.inputs }
                let response = try await embed(MLEmbedRequest(inputs: inputs, purpose: .document))
                try check(visit)
                guard response.modelId == "embeddinggemma-2", response.generation == installed,
                      response.purpose == .document, response.dimensions == 256, response.embeddings.count == inputs.count
                else { throw URLError(.cannotDecodeContentData) }
                var offset = 0
                for document in group {
                    let end = offset + document.inputs.count
                    next[document.id] = (document.key, try Self.vector(response.embeddings[offset..<end]))
                    offset = end
                }
            }
        }
        try await checkAccess(visit)
        return next
    }

    private func documents(for tasks: [TaskRecord], features: DaemonFeatures?, visit: Visit) async throws
        -> [SessionSummaryRequest.Selection: [String]] {
        guard let features, let host = features.host else { return [:] }
        let eligible = tasks.filter { SessionSummaryRequest.Selection($0, host: host)?.canReadBatch(on: features) == true }
        guard let request = SessionSummaryRequest(tasks: eligible, features: features, local: true, visible: []) else { return [:] }
        try await checkAccess(visit)
        let data = try await read(request)
        try await checkAccess(visit)
        let loaded = try request.read(data)
        try await MainActor.run { [observe] in
            guard visit.isCurrent() else { throw CancellationError() }
            observe(request, loaded)
        }
        var result: [SessionSummaryRequest.Selection: [String]] = [:]
        for row in loaded {
            let inputs = Self.generatedInputs(row)
            if !inputs.isEmpty { result[row.selection] = inputs }
        }
        return result
    }

    // Pending turns may carry both sides of a conversation even when no excerpt was requested.
    nonisolated static func generatedInputs(_ row: SessionSummary) -> [String] {
        guard row.hasDigest else { return [] }
        // A first turn above the helper limit can carry a placeholder
        // title as well as a status. Neither describes the subject.
        let title = row.chapter.title.map(TaskPresentation.oneLine) == "Summary unavailable" ? nil : row.chapter.title
        let chapter = [title, row.chapter.summary].compactMap { $0 }
            .map(TaskPresentation.oneLine).filter(SessionChapters.isGenerated).joined(separator: " ")
        let latest = TaskPresentation.oneLine(row.latest.summary)
        var inputs = chapter.isEmpty ? [] : [chapter]
        if SessionChapters.isGenerated(latest), latest != chapter { inputs.append(latest) }
        return inputs
    }

    private static func label(_ source: String) -> String {
        // TaskPresentation.title can substitute the first prompt line or the working directory.
        let label = TaskPresentation.oneLine(String(source.prefix(160)))
        return label.utf8.count <= 640 && label.rangeOfCharacter(from: .controlCharacters) == nil ? label : ""
    }

    private static func vector(_ items: ArraySlice<MLEmbeddingItem>) throws -> [Float] {
        func unit(_ vector: [Float]) throws -> [Float] {
            let length = vector.reduce(Float.zero) { $0 + $1 * $1 }.squareRoot()
            guard vector.count == 256, length > 0 else { throw URLError(.cannotDecodeContentData) }
            return vector.map { $0 / length }
        }
        let chapter = try unit(items[items.startIndex].vecInt8.map(Float.init))
        guard items.count == 2 else { return chapter }
        let turn = try unit(items[items.startIndex + 1].vecInt8.map(Float.init))
        // Favor the current chapter over details specific to its most recent turn.
        return try unit(zip(chapter, turn).map { 3 * $0.0 + $0.1 })
    }
}
