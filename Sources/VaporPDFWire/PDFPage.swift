// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CoreGraphics
import Darwin
import Foundation

/// spec[ref session.attachment.verified]
/// The worker announces itself before the parent releases any PDF bytes. Only
/// page one returns, as two big-endian UInt32 dimensions and fixed-layout RGBA.
package enum PDFPage {
    package static let byteLimit = 8 * 1024 * 1024
    package enum Size: String, Sendable {
        case compact, regular
        package var pixels: Int { self == .compact ? 640 : 1280 }
    }
    package static let launchFlag = "--render-local-pdf-page"
    package static let ready: UInt8 = 1

    /// Invoked before creating NSApplication or initializing the main app.
    package static func drawFirstPage(size: Size) -> Bool {
        // The parent also enforces the deadline while reading, including launch time.
        alarm(4)
        do {
            try FileHandle.standardOutput.write(contentsOf: Data([ready]))
        } catch { return false }
        var bytes = Data()
        do {
            while let part = try FileHandle.standardInput.read(upToCount: min(64 * 1024, byteLimit + 1 - bytes.count)), !part.isEmpty {
                bytes.append(part)
                guard bytes.count <= byteLimit else { return false }
            }
        } catch { return false }
        guard bytes.count >= 5, bytes.starts(with: "%PDF-".utf8),
              let source = CGDataProvider(data: bytes as CFData), let document = CGPDFDocument(source),
              !document.isEncrypted, let page = document.page(at: 1) else { return false }
        let box = page.getBoxRect(.cropBox)
        let angle = page.rotationAngle % 360
        guard [0, 90, 180, 270, -90, -180, -270].contains(angle),
              [box.minX, box.minY, box.maxX, box.maxY].allSatisfy({ $0.isFinite && abs($0) <= 1_000_000 }),
              (0.25...32_768).contains(box.width), (0.25...32_768).contains(box.height) else { return false }
        let rotated = abs(angle) % 180 == 90
        let width = rotated ? box.height : box.width
        let height = rotated ? box.width : box.height
        let maxSide = max(width, height)
        let pixelWidth = max(1, Int((width / maxSide * CGFloat(size.pixels)).rounded()))
        let pixelHeight = max(1, Int((height / maxSide * CGFloat(size.pixels)).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: pixelWidth, height: pixelHeight, bitsPerComponent: 8, bytesPerRow: pixelWidth * 4,
                                      space: space, bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return false }
        let bounds = CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(bounds)
        // Quartz centers small pages at their natural size. Scale the rotated
        // page space explicitly so both compact and Retina previews fill the thumbnail.
        context.scaleBy(x: CGFloat(pixelWidth) / width, y: CGFloat(pixelHeight) / height)
        context.concatenate(page.getDrawingTransform(.cropBox, rect: CGRect(x: 0, y: 0, width: width, height: height),
                                                     rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)
        guard let pixels = context.data else { return false }
        do {
            let header = [UInt32(pixelWidth).bigEndian, UInt32(pixelHeight).bigEndian].withUnsafeBytes { Data($0) }
            try FileHandle.standardOutput.write(contentsOf: header)
            try withExtendedLifetime(context) {
                try FileHandle.standardOutput.write(contentsOf: Data(bytesNoCopy: pixels, count: pixelWidth * pixelHeight * 4, deallocator: .none))
            }
            return true
        } catch { return false }
    }
}
