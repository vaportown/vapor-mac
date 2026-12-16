// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Darwin
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import VaporMacCore
import VaporPDFWire
import VaporUI

/// Reads only an explicitly attached local file, through one descriptor from the revision check through the read.
enum SelectedAttachmentPreview {
    case text(String, truncated: Bool)
    case image(CGImage)
    case pdf(CGImage)
    case media(SelectedMediaSource)
    case metadata(VaporViewNode)
    case unavailable(String)

    private static let textLimit = 256 * 1024
    private static let imageLimit = 32 * 1024 * 1024

    static func revision(at path: String) -> ComposerAttachment.FileRevision? {
        ComposerAttachment.FileRevision.read(at: path)
    }

    static func revision(_ info: stat) -> ComposerAttachment.FileRevision? {
        ComposerAttachment.FileRevision.read(info)
    }

    static func read(_ attachment: ComposerAttachment, details: Bool = false, pdfSize: SelectedPDFPreview.Size = .compact,
                     pdfExecutable: PDFRenderer? = nil) -> Self {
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
        if details {
            return fileDetails(handle: handle, revision: expected, type: type)
        }
        let declaredPDF = type?.conforms(to: .pdf) == true
        if declaredPDF || ext.isEmpty {
            var prefix = [UInt8](repeating: 0, count: 5)
            let hasSignature = pread(descriptor, &prefix, prefix.count, 0) == prefix.count && prefix.elementsEqual("%PDF-".utf8)
            if declaredPDF || hasSignature {
                let image = if hasSignature, expected.bytes <= SelectedPDFPreview.byteLimit {
                    SelectedPDFPreview.read(handle: handle, size: pdfSize, executable: pdfExecutable)
                } else { nil as CGImage? }
                guard fstat(descriptor, &info) == 0, revision(info) == expected, revision(at: attachment.path) == expected else {
                    return .unavailable("The file changed. Choose it again to preview this version.")
                }
                if let image { return .pdf(image) }
                try? handle.seek(toOffset: 0)
                let note = expected.bytes > SelectedPDFPreview.byteLimit ? "PDF previews support files up to 8 MiB." : "First page unavailable."
                return fileDetails(handle: handle, revision: expected, type: hasSignature ? .pdf : type, previewNote: note)
            }
        }
        if let type, type.conforms(to: .movie) || type.conforms(to: .audio) {
            return SelectedMediaSource.open(handle: handle, attachment: attachment, type: type)
                .map(Self.media) ?? .unavailable("This audio or video format could not be previewed.")
        }
        let isImage = attachment.kind == .image || type?.conforms(to: .image) == true
        let isText = attachment.kind == .text || type?.conforms(to: .text) == true || ext.isEmpty
            || ["rs", "toml", "yaml", "yml", "json", "jsonl", "md", "log", "csv", "sql", "sh", "go", "tsx", "jsx"].contains(ext)
        if isImage, expected.bytes > imageLimit { return .unavailable("Image previews support files up to 32 MiB.") }
        guard isText || isImage else { return fileDetails(handle: handle, revision: expected, type: type) }
        let count = min(Int(expected.bytes), isImage ? imageLimit : textLimit)
        // Binary files with no extension can enter the text path. One header suffices for their card.
        let initialCount = isImage ? count : min(count, 100)
        guard var data = try? handle.read(upToCount: initialCount) ?? Data(), data.count == initialCount else {
            return .unavailable("The file could not be read. Choose it again.")
        }
        let binaryHeader = !isImage && data.contains(0)
        if !binaryHeader && initialCount < count {
            guard let rest = try? handle.read(upToCount: count - initialCount), rest.count == count - initialCount else {
                return .unavailable("The file could not be read. Choose it again.")
            }
            data.append(rest)
        }
        guard fstat(descriptor, &info) == 0, revision(info) == expected else {
            return .unavailable("The file changed. Choose it again to preview this version.")
        }
        if isImage { return imagePreview(data) }
        if binaryHeader || data.contains(0) { return .metadata(metadataCard(header: data.prefix(100), revision: expected, type: type)) }
        let truncated = expected.bytes > count
        // A prefix may end inside one UTF-8 scalar. Never trim bytes from a complete file.
        for trailingBytes in 0...(truncated ? min(3, data.count) : 0) {
            if let text = String(data: data.dropLast(trailingBytes), encoding: .utf8) {
                return .text(text, truncated: truncated)
            }
        }
        if ext.isEmpty && attachment.kind != .text {
            return .metadata(metadataCard(header: data.prefix(100), revision: expected, type: type))
        }
        return .unavailable("A text preview needs a UTF-8 file.")
    }

    /// Inspect only the selected descriptor. Database details never require opening SQLite or its sidecars.
    private static func fileDetails(handle: FileHandle, revision expected: ComposerAttachment.FileRevision, type: UTType?,
                                    previewNote: String? = nil) -> Self {
        let count = Int(min(expected.bytes, 100))
        var info = stat()
        guard let header = try? handle.read(upToCount: count) ?? Data(), header.count == count,
              fstat(handle.fileDescriptor, &info) == 0, revision(info) == expected else {
            return .unavailable("The file changed. Choose it again to see its details.")
        }
        return .metadata(metadataCard(header: header, revision: expected, type: type, previewNote: previewNote))
    }

    private static func metadataCard(header: Data, revision: ComposerAttachment.FileRevision, type: UTType?,
                                     previewNote: String? = nil) -> VaporViewNode {
        let declared = type.flatMap { $0.isDynamic ? nil : $0.localizedDescription }
        var rows = [
            VaporKeyValueRow(label: "File type", value: declared ?? "File", monospace: false),
            VaporKeyValueRow(label: "Size", value: revision.bytes.formatted(.byteCount(style: .file, allowedUnits: .bytes, spellsOutZero: false))),
            VaporKeyValueRow(label: "Modified", value: Date(timeIntervalSince1970: TimeInterval(revision.modifiedSeconds))
                .formatted(date: .abbreviated, time: .shortened), monospace: false),
        ]
        if let previewNote {
            rows.append(VaporKeyValueRow(label: "Preview", value: previewNote, monospace: false))
        }
        // SQLite stores multibyte header fields big-endian. A one in the page-size field means 64 KiB.
        if header.count == 100, header.starts(with: "SQLite format 3\0".utf8),
           header[21..<24].elementsEqual([64, 32, 32]) {
            let field = Int(header[16]) << 8 | Int(header[17])
            let pageSize = field == 1 ? 65_536 : field
            if (512...65_536).contains(pageSize), pageSize.nonzeroBitCount == 1, revision.bytes >= pageSize {
                rows.append(VaporKeyValueRow(label: "Header", value: "SQLite 3", monospace: false))
                rows.append(VaporKeyValueRow(label: "Page size", value: Int64(pageSize).formatted(.byteCount(style: .file, allowedUnits: .bytes, spellsOutZero: false))))
                if header[56..<59].allSatisfy({ $0 == 0 }),
                   let encoding = [1: "UTF-8", 2: "UTF-16LE", 3: "UTF-16BE"][Int(header[59])] {
                    rows.append(VaporKeyValueRow(label: "Text encoding", value: encoding))
                }
            }
        }
        return .keyValueCard(title: "File details", rows: rows)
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
    var pdfExecutable: PDFRenderer? = nil
    @State private var pdfSize: SelectedPDFPreview.Size = .compact
    private struct Request: Equatable {
        let file: ComposerAttachment
        let details: Bool
        let pdfSize: SelectedPDFPreview.Size
    }
    @State private var detailsFor: ComposerAttachment?
    @State private var loaded: (request: Request, preview: SelectedAttachmentPreview)?
    private var request: Request {
        let ext = (attachment.path as NSString).pathExtension.lowercased()
        return Request(file: attachment, details: detailsFor == attachment,
                       pdfSize: detailsFor != attachment && (ext.isEmpty || ext == "pdf") ? pdfSize : .compact)
    }
    private var preview: SelectedAttachmentPreview? { loaded?.request == request ? loaded?.preview : nil }

    private var canShowDetails: Bool { preview != nil && attachment.fileRevision != nil && !showingMetadata }

    @ViewBuilder private var previewActions: some View {
        if request.details {
            Button("Show preview") { detailsFor = nil }
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                .accessibilityIdentifier("vapor.attachment.preview.content")
        } else if canShowDetails {
            Button("File details") { detailsFor = attachment }
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                .accessibilityIdentifier("vapor.attachment.preview.details")
        }
        if let remove {
            Button("Remove attachment", action: remove)
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                .help("Remove this file from the prompt.")
        }
    }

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
            }.vaporPageMargin()
            VaporHairline()
            switch preview {
            case .text(let content, let truncated):
                VaporSmoothScrollView {
                    Text(verbatim: content)
                        .font(VaporFont.code(NSFont.systemFontSize, inheriting: .system(.body, design: .monospaced)))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).vaporPageMargin()
                }
                if truncated { Text("Showing the first 256 KiB.").font(VaporFont.reading(12)).vaporPageMargin() }
            case .image(let image):
                Image(decorative: image, scale: 1).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: .infinity).vaporPageMargin()
            case .pdf(let page):
                Image(page, scale: 1, label: Text("First page of " + attachment.displayName))
                    .resizable().scaledToFit()
                    .accessibilityIdentifier("vapor.attachment.preview.pdf")
                    .frame(maxWidth: .infinity, maxHeight: .infinity).vaporPageMargin()
                Text("Page 1").font(VaporFont.regular(12)).vaporPageMargin()
            case .media(let source):
                SelectedMediaPlayer(source: source).vaporPageMargin()
            case .metadata(let node):
                VaporSmoothScrollView {
                    VaporSlotRenderer(node: node).frame(maxWidth: .infinity, alignment: .leading).vaporPageMargin()
                }
                .accessibilityIdentifier("vapor.attachment.preview.metadata")
            case .unavailable(let message):
                Text(message).font(VaporFont.reading(12)).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center).vaporPageMargin()
            case nil:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if canShowDetails || request.details || remove != nil {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { previewActions }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 8) { previewActions }
                }
                .vaporPageMargin()
            }
        }
        .padding(.vertical, VaporPageMargin.regular.rawValue).frame(minWidth: 280, idealWidth: 520, minHeight: 180, idealHeight: 360)
        .foregroundStyle(VaporTheme.ink).background(VaporTheme.fieldBg)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vapor.attachment.preview")
        .onGeometryChange(for: Bool.self) { $0.size.width >= 440 } action: { wide in
            pdfSize = wide ? .regular : .compact
        }
        .task(id: request) {
            let selected = request
            loaded = nil
            let executable = pdfExecutable
            let worker = Task.detached(priority: .userInitiated) {
                SelectedAttachmentPreview.read(selected.file, details: selected.details, pdfSize: selected.pdfSize,
                                               pdfExecutable: executable)
            }
            let value = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled else { return }
            loaded = (selected, value)
        }
    }

    private var showingMetadata: Bool {
        if case .metadata = preview { return true }
        return false
    }
}
