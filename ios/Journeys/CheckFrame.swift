// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

// A SwiftUI onAppear checkpoint can precede the first composited frame.
// Check for visible content independently of the app's model assertions.
import CoreGraphics
import Foundation
import ImageIO

let width = 240
let height = 480

func hasContent(_ pixels: [UInt8]) -> Bool {
    // Ignore the status bar, Dynamic Island, home indicator and tab bar.
    // Look for edges in several rows, in either light or dark appearance.
    var rows = 0
    for y in (height / 8)..<(height * 7 / 8) {
        let start = y * width
        for x in (width / 12)..<(width * 11 / 12) {
            let i = start + x
            if abs(Int(pixels[i]) - Int(pixels[i - 1])) >= 24 {
                rows += 1
                if rows == 6 { return true }
                break
            }
        }
    }
    return false
}

func rendered(_ png: Data) -> Bool? {
    guard let source = CGImageSourceCreateWithData(png as CFData, nil),
          CGImageSourceGetType(source) as String? == "public.png",
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
          min(image.width, image.height) >= width else { return nil }
    var pixels = [UInt8](repeating: 0, count: width * height)
    let decoded = pixels.withUnsafeMutableBytes { buffer -> Bool in
        guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: width,
                                      space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
    }
    return decoded ? hasContent(pixels) : nil
}

func checkSystemBars() {
    for background in [UInt8(255), 0] {
        var pixels = [UInt8](repeating: background, count: width * height)
        for y in 0..<height where y < 48 || y >= height - 48 {
            pixels[y * width + 120] = 255 - background
        }
        for y in 200..<280 { pixels[y * width + 8] = 255 - background }
        precondition(!hasContent(pixels), "System bars alone cannot prove that the app drew a frame")
        for y in 100..<110 { pixels[y * width + 32] = 255 - background }
        precondition(hasContent(pixels), "Missing visible content")
    }
}

// Accept only the bytes of the runner's screenshot. No launch flags or file access.
checkSystemBars()
guard let visible = rendered(FileHandle.standardInput.readDataToEndOfFile()) else {
    FileHandle.standardError.write(Data("Expected a readable iPhone PNG.\n".utf8))
    exit(1)
}
if !visible { exit(75) }
