// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VaporMacCore

/// Files supplied by the local host have an opaque ID, never a local path.
/// Verify each listing, then bind the selected row to a fresh metadata read.
package struct PanelFile: Codable, Identifiable, Sendable, Equatable {
    package let id: String
    let name: String
    let mime: String
    let bytes: Int
    let sha256: String

    package static let mediaLimit = 44 + 44_100 * 4 * 240
    package static func validID(_ value: String) -> Bool {
        ConversationPanel.validFileID(value)
    }

    var typeLabel: String {
        switch mime {
        case "application/pdf": "PDF"
        case "application/vnd.vapor.music+json": "Music"
        case "application/octet-stream" where name.lowercased().hasSuffix(".vmusic"): "Music"
        case "application/json", "application/x-ndjson": "JSON"
        case "text/markdown": "Markdown"
        case "image/svg+xml": "SVG"
        case "image/jpeg": "JPEG"
        case "image/png": "PNG"
        case "image/heic": "HEIC"
        case "image/avif": "AVIF"
        case "image/webp": "WebP"
        case "image/gif": "GIF"
        default:
            if let ext = Self.mediaExtension(for: mime) { ext.uppercased() }
            else if mime.hasPrefix("text/") { "Text" }
            else { "File" }
        }
    }

    var valid: Bool {
        Self.validID(id) && bytes >= 0 && sha256.utf8.count == 64
            && sha256.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            && !name.isEmpty && name.utf8.count <= 255 && name != "." && !name.contains("..")
            && !name.contains("/") && !name.contains("\\")
            && !name.unicodeScalars.contains { $0.properties.generalCategory == .control
                || (0x2028...0x202e).contains($0.value) || (0x2066...0x206f).contains($0.value) }
            && !mime.isEmpty && mime.utf8.count <= 128 && mime.utf8.allSatisfy { (32...126).contains($0) }
    }

    func matches(_ data: Data) -> Bool {
        bytes == data.count && SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == sha256
    }

    struct Page: Codable, Sendable {
        let files: [PanelFile]
        let next_cursor: String?
    }

    static func list(_ source: PanelLibrary, _ scope: FieldSubject, after: String?) async throws -> Page {
        guard after.map(validID) != false else { throw CocoaError(.coderInvalidValue) }
        let data = try await source.run(scope, .files, after, Data())
        let page = try JSONDecoder().decode(Page.self, from: data)
        guard page.files.count <= 16 else { throw CocoaError(.fileReadCorruptFile) }
        var last = after ?? ""
        for file in page.files {
            guard file.valid, file.id > last else { throw CocoaError(.fileReadCorruptFile) }
            last = file.id
        }
        if let next = page.next_cursor {
            guard validID(next), next > (after ?? ""), next == last else { throw CocoaError(.fileReadCorruptFile) }
        }
        return page
    }

    static func read(_ source: PanelLibrary, _ scope: FieldSubject, id: String) async throws -> PanelFile {
        guard validID(id) else { throw CocoaError(.coderInvalidValue) }
        let data = try await source.run(scope, .meta, id, Data())
        let file = try JSONDecoder().decode(Self.self, from: data)
        guard file.id == id, file.valid else { throw CocoaError(.fileReadCorruptFile) }
        return file
    }

    @concurrent func contents(_ source: PanelLibrary, _ scope: FieldSubject, musicAudio: Bool = false) async throws -> Data {
        let limit = musicAudio && mime == "audio/wav" ? MusicTake.audioLimit : Self.mediaLimit
        guard valid, bytes <= limit else { throw CocoaError(.fileReadTooLarge) }
        try Task.checkCancellation()
        let data = try await source.run(scope, .cat, id, Data())
        guard matches(data) else { throw CocoaError(.fileReadCorruptFile) }
        try Task.checkCancellation()
        return data
    }

    enum Preview: Sendable {
        case text(String)
        case image(CGImage)
        case media(SelectedMediaSource)
        case details(String)
    }

    package static func mediaExtension(for mime: String) -> String? {
        switch mime {
        case "audio/wav": "wav"
        case "audio/mp4": "m4a"
        case "audio/mpeg": "mp3"
        case "audio/x-caf": "caf"
        case "audio/flac": "flac"
        case "video/mp4": "mp4"
        case "video/quicktime": "mov"
        case "video/x-m4v": "m4v"
        default: nil
        }
    }

    var playable: Bool { Self.mediaExtension(for: mime) != nil && bytes <= Self.mediaLimit }

    // spec[impl files.preview.panel]
    @concurrent func preview(_ source: PanelLibrary, _ scope: FieldSubject, includeMedia: Bool) async throws -> Preview {
        if let ext = Self.mediaExtension(for: mime) {
            guard playable else { return .details("This media file exceeds the preview limit.") }
            guard includeMedia else { return .details("Load audio or video to preview this file.") }
            let data = try await contents(source, scope)
            guard let media = SelectedMediaSource.openVerifiedMedia(data, ext: ext) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return .media(media)
        }
        if mime == "application/pdf" {
            guard bytes <= 8 * 1024 * 1024 else { return .details("PDF previews support files up to 8 MiB.") }
            let data = try await contents(source, scope)
            guard let image = source.pdf?(data) else { return .details("First page unavailable.") }
            return .image(image)
        }
        let types: [String: [String]] = [
            "image/png": [UTType.png.identifier], "image/jpeg": [UTType.jpeg.identifier],
            "image/heic": [UTType.heic.identifier], "image/webp": [UTType.webP.identifier],
            "image/gif": [UTType.gif.identifier], "image/avif": ["public.avif", "public.avif-sequence"]
        ]
        if let expected = types[mime] {
            guard bytes <= 12 * 1024 * 1024 else { return .details("Image previews support files up to 12 MiB.") }
            let data = try await contents(source, scope)
            guard let image = Self.thumbnail(data, types: expected) else { throw CocoaError(.fileReadCorruptFile) }
            return .image(image)
        }
        guard mime.hasPrefix("text/") || ["application/json", "application/x-ndjson", "application/vnd.vapor.music+json",
                                          "image/svg+xml", "application/octet-stream"].contains(mime)
        else { return .details("No preview for this type of file.") }
        guard bytes <= 256 * 1024 else { return .details("Text previews support files up to 256 KiB.") }
        let data = try await contents(source, scope)
        guard let text = String(data: data, encoding: .utf8), !data.contains(0) else {
            return .details("A text preview needs a UTF-8 file.")
        }
        return .text(text)
    }

    package static func thumbnail(_ bytes: Data, types: [String], pixelLimit: Int = 150_000_000) -> CGImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard bytes.count <= 12 * 1024 * 1024, let source = CGImageSourceCreateWithData(bytes as CFData, options),
              let type = CGImageSourceGetType(source) as String?, types.contains(type),
              let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = metadata[kCGImagePropertyPixelWidth] as? Int, let height = metadata[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= pixelLimit / height else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1600
        ] as CFDictionary)
    }
}
#endif
