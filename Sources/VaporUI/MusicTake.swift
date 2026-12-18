// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import Foundation
import VaporMacCore

extension PanelFile {
    func accepts(id: String, project: Bool) -> Bool {
        guard valid, self.id == id else { return false }
        if project {
            return (1...MusicProject.limit).contains(bytes) && (mime == "application/vnd.vapor.music+json"
                || (mime == "application/octet-stream" && name.lowercased().hasSuffix(".vmusic")))
        }
        return mime == "audio/wav" && (48...MusicTake.audioLimit).contains(bytes)
    }
}

/// The local Music project and its audio are two independently verified
/// Files. Verify the project hash on the tab before exposing its score.
package struct MusicTake: Sendable {
    package static let audioLimit = MusicProject.audioLimit
    private let source: MusicProject
    var title: String { source.title }
    var credits: String { source.credits }
    var playerLink: String? { source.playerLink }
    var project: Data { source.bytes }
    let audioID: String

    init(bytes: Data, audioID: String) throws {
        guard PanelFile.validID(audioID) else { throw CocoaError(.fileReadCorruptFile) }
        source = try MusicProject(bytes: bytes)
        self.audioID = audioID
    }

    static func isWAV(_ audio: Data) -> Bool { MusicProject.isWAV(audio) }

    // spec[impl app.music.project]
    static func load(_ library: PanelLibrary, _ scope: FieldSubject, tab: ConversationPanel.Tab) async throws -> Self {
        let ids = tab.target?.components(separatedBy: ":") ?? []
        guard tab.app == .music, ids.count == 2, ids.allSatisfy(PanelFile.validID), ids[0] != ids[1] else {
            throw CocoaError(.coderInvalidValue)
        }
        let bytes = try await read(library, scope, id: ids[0], projectTab: tab.id)
        return try Self(bytes: bytes, audioID: ids[1])
    }

    func preview(_ library: PanelLibrary, _ scope: FieldSubject) async throws -> SelectedMediaSource {
        let audio = try await Self.read(library, scope, id: audioID, projectTab: nil)
        guard let stream = SelectedMediaSource.openMusic(audio) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return stream
    }

    private static func read(_ library: PanelLibrary, _ scope: FieldSubject, id: String, projectTab: String?) async throws -> Data {
        let meta = try await PanelFile.read(library, scope, id: id)
        guard meta.accepts(id: id, project: projectTab != nil),
              projectTab.map({ $0 == "take-" + meta.sha256 }) != false else { throw CocoaError(.fileReadCorruptFile) }
        return try await meta.contents(library, scope, musicAudio: projectTab == nil)
    }
}
#endif
