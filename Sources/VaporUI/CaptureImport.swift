// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Darwin
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers
#if !VAPOR_SHARE_EXTENSION
import VaporMacCore
#endif

/// Only the picker-selected copy is read. Rasterize the first frame in a fresh
/// sRGB bitmap before encoding, so no GPS, filename, or embedded preview survives.
public enum CaptureImport {
    enum Failure: Error { case invalid }
    static let inputLimit = 24 * 1024 * 1024

    // spec[impl files.ingest.regular-only]
    public static func read(_ file: URL) throws -> Data {
        guard file.isFileURL else { throw Failure.invalid }
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        let fd = file.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) } ?? -1
        }
        guard fd >= 0 else { throw Failure.invalid }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var before = stat()
        var after = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              before.st_size > 0, before.st_size <= inputLimit,
              let data = try handle.read(upToCount: Int(before.st_size) + 1),
              data.count == before.st_size, fstat(fd, &after) == 0,
              before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else { throw Failure.invalid }
        return data
    }

    public static func file(_ file: URL) throws -> ReviewedCapture {
        let data = try read(file)
        if let pdf = ReviewedCapture(kind: .pdf, data: data) {
            guard let document = PDFDocument(data: data), !document.isLocked, document.pageCount > 0 else { throw Failure.invalid }
            return pdf
        }
        if let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetType(source) != nil { return try photo(data) }
        guard let text = ReviewedCapture(kind: .text, data: data) else { throw Failure.invalid }
        return text
    }

    public static func photo(_ data: Data) throws -> ReviewedCapture {
        guard data.count <= inputLimit, let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source),
              [UTType.jpeg, .png, .heic, .heif, .tiff, .gif, .webP].contains(where: { $0.identifier == type as String }),
              let color = CGColorSpace(name: CGColorSpace.sRGB) else { throw Failure.invalid }
        for edge in [1600, 1024, 640, 400] {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: edge
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                  image.width <= edge, image.height <= edge,
                  let canvas = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                         bytesPerRow: 0, space: color, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
                throw Failure.invalid
            }
            let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            canvas.setFillColor(gray: 1, alpha: 1)
            canvas.fill(bounds)
            canvas.draw(image, in: bounds)
            let result = NSMutableData()
            guard let snapshot = canvas.makeImage(),
                  let output = CGImageDestinationCreateWithData(result, UTType.jpeg.identifier as CFString, 1, nil) else {
                throw Failure.invalid
            }
            CGImageDestinationAddImage(output, snapshot, [kCGImageDestinationLossyCompressionQuality: 0.78] as CFDictionary)
            guard CGImageDestinationFinalize(output) else { throw Failure.invalid }
            if let copy = ReviewedCapture(kind: .jpeg, data: result as Data) { return copy }
        }
        throw Failure.invalid
    }
}
