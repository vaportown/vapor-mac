// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Darwin
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import VaporMacCore
import VaporUI

/// Reads only an explicitly attached local file, through one descriptor from the revision check through the read.
enum SelectedAttachmentPreview {
    case text(String, truncated: Bool)
    case image(CGImage)
    case media(SelectedMediaSource)
    case unavailable(String)

    private static let textLimit = 256 * 1024
    private static let imageLimit = 32 * 1024 * 1024

    static func revision(at path: String) -> ComposerAttachment.FileRevision? {
        var info = stat()
        guard fstatat(AT_FDCWD, path, &info, 0) == 0 else { return nil }
        return revision(info)
    }

    static func revision(_ info: stat) -> ComposerAttachment.FileRevision? {
        guard info.st_mode & S_IFMT == S_IFREG else { return nil }
        return .init(device: Int64(info.st_dev), inode: info.st_ino, bytes: info.st_size,
                     modifiedSeconds: Int64(info.st_mtimespec.tv_sec), modifiedNanoseconds: Int64(info.st_mtimespec.tv_nsec))
    }

    static func read(_ attachment: ComposerAttachment) -> Self {
        if attachment.kind == .folder { return .unavailable("Choose a file inside this folder to preview it.") }
        guard let expected = attachment.fileRevision else { return .unavailable("Choose this file again to preview it.") }
        let descriptor = open(attachment.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return .unavailable("The file moved or access ended. Choose it again.") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, revision(info) == expected else {
            return .unavailable("The file changed. Choose it again to preview this version.")
        }
        let ext = URL(fileURLWithPath: attachment.path).pathExtension.lowercased()
        let type = UTType(filenameExtension: ext)
        if let type, type.conforms(to: .movie) || type.conforms(to: .audio) {
            return SelectedMediaSource.open(handle: handle, attachment: attachment, type: type)
                .map(Self.media) ?? .unavailable("This audio or video format could not be previewed.")
        }
        let isImage = attachment.kind == .image || type?.conforms(to: .image) == true
        let isText = attachment.kind == .text || type?.conforms(to: .text) == true || ext.isEmpty
            || ["rs", "toml", "yaml", "yml", "json", "jsonl", "md", "log", "csv", "sql", "sh", "go", "tsx", "jsx"].contains(ext)
        if isImage, expected.bytes > imageLimit { return .unavailable("Image previews support files up to 32 MiB.") }
        guard isText || isImage else { return .unavailable("A preview is unavailable for this file type.") }
        let count = min(Int(expected.bytes), isImage ? imageLimit : textLimit)
        guard let data = try? handle.read(upToCount: count) ?? Data(), data.count == count,
              fstat(descriptor, &info) == 0, revision(info) == expected else {
            return .unavailable("The file could not be read. Choose it again.")
        }
        if isImage { return imagePreview(data) }
        let truncated = expected.bytes > count
        guard !data.contains(0) else { return .unavailable("This file contains binary data.") }
        // A prefix may end inside one UTF-8 scalar. Never trim bytes from a complete file.
        for trailingBytes in 0...(truncated ? min(3, data.count) : 0) {
            if let text = String(data: data.dropLast(trailingBytes), encoding: .utf8) {
                return .text(text, truncated: truncated)
            }
        }
        return .unavailable("A text preview needs a UTF-8 file.")
    }

    private static func imagePreview(_ data: Data) -> Self {
        let rasterTypes: Set<String> = ["public.png", "public.jpeg", "com.compuserve.gif", "public.heic",
                                        "public.heif", "public.tiff", "org.webmproject.webp", "com.microsoft.bmp"]
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let type = CGImageSourceGetType(source) as String?, rasterTypes.contains(type),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 150_000_000 / height else {
            return .unavailable("This image could not be previewed.")
        }
        let thumbnail = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                         kCGImageSourceCreateThumbnailWithTransform: true,
                         kCGImageSourceThumbnailMaxPixelSize: 1440] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnail) else {
            return .unavailable("This image could not be previewed.")
        }
        return .image(image)
    }
}

struct SelectedAttachmentSheet: View {
    let attachment: ComposerAttachment
    var back: (() -> Void)? = nil
    var remove: (() -> Void)? = nil
    let close: () -> Void
    @State private var preview: SelectedAttachmentPreview?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                if let back {
                    Button(action: back) { Label("Back", systemImage: "chevron.left") }
                        .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                }
                Text(attachment.displayName).font(VaporFont.regular(16)).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Close", action: close)
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary))
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("vapor.attachment.preview.close")
            }
            VaporHairline()
            switch preview {
            case .text(let content, let truncated):
                VaporSmoothScrollView {
                    Text(verbatim: content)
                        .font(VaporFont.code(NSFont.systemFontSize, inheriting: .system(.body, design: .monospaced)))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if truncated { Text("Showing the first 256 KiB.").font(VaporFont.regular(12)) }
            case .image(let image):
                Image(decorative: image, scale: 1).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: .infinity)
            case .media(let source):
                SelectedMediaPlayer(source: source)
            case .unavailable(let message):
                Text(message).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            case nil:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let remove {
                Button("Remove attachment", action: remove)
                    .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                    .help("Remove this file from the prompt.")
            }
        }
        .padding(16).frame(minWidth: 280, idealWidth: 520, minHeight: 180, idealHeight: 360)
        .foregroundStyle(VaporTheme.ink).background(VaporTheme.fieldBg)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.attachment.preview")
        .task(id: attachment) {
            let file = attachment
            let result = await Task.detached(priority: .userInitiated) { SelectedAttachmentPreview.read(file) }.value
            if !Task.isCancelled { preview = result }
        }
    }
}
