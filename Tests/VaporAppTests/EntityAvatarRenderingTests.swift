// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import XCTest
@testable import VaporUI

@MainActor
final class EntityAvatarRenderingTests: XCTestCase {
    // spec[verify session.grid.avatar] spec[verify session.grid.silhouette]
    func testAvatarPixelsMatchTheSeedAndTopicAtEachGridSize() throws {
        for kind in [EntityAvatar.Kind.session, .mission] {
            for (size, topic) in [(16, nil), (18, 0), (20, 3), (22, 2), (24, 7), (32, 1)] as [(Int, Int?)] {
                let seed = EntityAvatar(kind: kind, id: "guide", topic: topic)
                // The avatar uses an explicit tint when its caller supplies one.
                let project = kind == .session && size == 22
                let tint = project ? Color(.sRGB, red: 0.2, green: 0.6, blue: 0.8) : nil
                let ink: UInt32 = project ? 0x3399CC : seed.accent
                let view = VaporEntityAvatar(kind, id: "guide", size: CGFloat(size), topic: topic, tint: tint)
                for scale in [1, 2, 3] {
                    let renderer = ImageRenderer(content: view.environment(\.displayScale, CGFloat(scale)))
                    renderer.scale = CGFloat(scale)
                    let image = try XCTUnwrap(renderer.cgImage)
                    let side = size * scale
                    XCTAssertEqual(image.width, side)
                    XCTAssertEqual(image.height, side)
                    // Read the same sRGB bytes regardless of the display profile.
                    let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
                    let bitmap = try XCTUnwrap(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                                         bytesPerRow: side * 4, space: space,
                                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                    bitmap.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
                    let pixels = Data(bytes: try XCTUnwrap(bitmap.data), count: side * side * 4)
                    XCTAssertLessThan(pixels[3], 255)
                    // Check every ink cell and both centre lines through
                    // the margin, clear of the antialiased rounded corners.
                    for row in 0..<side {
                        let y = (2 * row + 1) * 7 / (2 * side)
                        for column in 0..<side {
                            let x = (2 * column + 1) * 7 / (2 * side)
                            guard x == 3 || y == 3 || ((1...5).contains(x) && (1...5).contains(y)) else { continue }
                            let offset = (row * side + column) * 4
                            let rgb = seed.isLit(column: x, row: y) ? ink : EntityAvatar.background
                            XCTAssertEqual(pixels[offset + 3], 255)
                            XCTAssertEqual(Int(pixels[offset]), Int(rgb >> 16), accuracy: 1)
                            XCTAssertEqual(Int(pixels[offset + 1]), Int((rgb >> 8) & 255), accuracy: 1)
                            XCTAssertEqual(Int(pixels[offset + 2]), Int(rgb & 255), accuracy: 1)
                        }
                    }
                }
            }
        }
    }
}
