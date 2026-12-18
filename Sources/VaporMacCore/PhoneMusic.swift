// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation

/// The original projects stay in Files. Each signed-in phone keeps a bounded
/// set of selections for the exact session, including when its panel closes.
// spec[impl app.music.project]
@MainActor @Observable public final class PhoneMusic {
    public struct Session: Hashable, Sendable {
        public let subject: FieldSubject
        private let record: PairedQuestionSession

        public init?(_ row: TaskRecord) {
            guard let host = row.hostId, !host.isEmpty, !row.id.isEmpty else { return nil }
            subject = FieldSubject(kind: .session, id: row.id, host: host, project: row.project)
            record = PairedQuestionSession(row)
        }
    }

    public struct Take: Identifiable, Sendable {
        public let id = UUID()
        public let project: MusicProject
        public fileprivate(set) var audio: Data?
    }

    public struct Page: Sendable {
        public fileprivate(set) var takes: [Take] = []
        public fileprivate(set) var focus: Take.ID?
        public var selected: Take? { takes.first { $0.id == focus } }
    }

    private var pages: [Session: Page] = [:]
    private var generation = UUID()
    public init() {}

    public func clear() {
        generation = UUID()
        pages.removeAll()
    }

    /// A signed-in account can temporarily move between hosts. A later
    /// session reusing an identifier must never inherit its predecessor.
    public func reconcile(_ rows: [TaskRecord]) {
        guard !pages.isEmpty else { return }
        let ids = Set(pages.keys.map { Data($0.subject.id.utf8) })
        let live = Set(rows.lazy.filter { ids.contains(Data($0.id.utf8)) }.compactMap(Session.init))
        if pages.keys.contains(where: { !live.contains($0) }) {
            pages = pages.filter { live.contains($0.key) }
            generation = UUID()
        }
    }

    public func open(_ session: Session, current: @escaping @MainActor () -> Bool) -> Visit {
        Visit(library: self, key: session, current: current)
    }

    /// Check ownership again when Files returns, before playback, and before
    /// exporting a project or link. Opening a link never changes the focus.
    @MainActor public final class Visit {
        private let library: PhoneMusic
        private let generation: UUID
        private let key: Session
        private let current: @MainActor () -> Bool

        fileprivate init(library: PhoneMusic, key: Session, current: @escaping @MainActor () -> Bool) {
            self.library = library
            generation = library.generation
            self.key = key
            self.current = current
        }

        public var page: Page? {
            guard library.generation == generation, current() else { return nil }
            return library.pages[key] ?? Page()
        }

        public func take(_ id: Take.ID) -> Take? { page?.takes.first { $0.id == id } }

        @discardableResult public func keep(_ project: MusicProject) throws -> Take.ID {
            guard var page else { throw CancellationError() }
            if let prior = page.takes.first(where: { $0.project.bytes == project.bytes }) { return prior.id }
            guard library.pages.values.reduce(0, { $0 + $1.takes.count }) < 16 else {
                throw CocoaError(.fileWriteOutOfSpace)
            }
            let take = Take(project: project)
            page.takes.append(take)
            page.focus = take.id
            library.pages[key] = page
            return take.id
        }

        public func attach(_ audio: Data, to id: Take.ID) throws {
            guard var page, page.focus == id, let index = page.takes.firstIndex(where: { $0.id == id }) else {
                throw CancellationError()
            }
            guard MusicProject.isWAV(audio) else { throw CocoaError(.fileReadCorruptFile) }
            if let previous = page.takes[index].audio {
                guard previous == audio else { throw CocoaError(.fileWriteFileExists) }
                return
            }
            let used = library.pages.values.reduce(0) { total, element in
                total + element.takes.reduce(0) { $0 + ($1.audio?.count ?? 0) }
            }
            guard used + audio.count <= MusicProject.audioLimit * 2 else { throw CocoaError(.fileWriteOutOfSpace) }
            page.takes[index].audio = audio
            library.pages[key] = page
        }

        public func select(_ id: Take.ID) {
            guard var page, page.takes.contains(where: { $0.id == id }) else { return }
            page.focus = id
            library.pages[key] = page
        }

        public func remove(_ id: Take.ID) {
            guard var page, let index = page.takes.firstIndex(where: { $0.id == id }) else { return }
            page.takes.remove(at: index)
            if page.focus == id { page.focus = page.takes.first?.id }
            library.pages[key] = page.takes.isEmpty ? nil : page
        }
    }
}

#if canImport(Darwin)
extension MusicProject {
    /// Read just the item selected by the document picker. Keep the file
    /// permission until the bounded read has checked its final revision.
    public static func read(_ file: URL, audio: Bool) async throws -> Data {
        guard file.isFileURL, file.pathExtension.lowercased() == (audio ? "wav" : "vmusic") else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        try Task.checkCancellation()
        let work = Task.detached(priority: .userInitiated) {
            guard file.startAccessingSecurityScopedResource() else { throw CocoaError(.fileReadNoPermission) }
            defer { file.stopAccessingSecurityScopedResource() }
            try Task.checkCancellation()
            return try ScopedSessionsFile.read(file, maximum: audio ? audioLimit : limit, credential: false)
        }
        return try await withTaskCancellationHandler {
            let result = try await work.value
            try Task.checkCancellation()
            return result
        } onCancel: { work.cancel() }
    }
}
#endif
