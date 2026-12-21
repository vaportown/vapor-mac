// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import Metal
import XCTest
@testable import VaporApp

final class SceneMetalTests: XCTestCase {
    @MainActor
    private func label(_ text: String, width: CGFloat = 154) -> CATextLayer {
        let layer = CATextLayer()
        layer.frame = CGRect(x: 0, y: 0, width: width, height: 24)
        layer.contentsScale = 2
        layer.alignmentMode = .natural
        layer.truncationMode = .end
        layer.string = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 15),
            .foregroundColor: NSColor(srgbRed: 0.2, green: 0.7, blue: 1, alpha: 1)
        ])
        return layer
    }

    @MainActor
    private func render(_ pass: SceneMetalPass, _ lines: [SceneMetalLine],
                        _ surface: MTLTexture) async throws -> [UInt8] {
        let commands = try XCTUnwrap(pass.submit(lines, to: surface))
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while commands.status != .completed, commands.status != .error, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        guard commands.status == .completed else {
            XCTFail("The offscreen pass failed or did not finish within five seconds.")
            return []
        }
        let stride = surface.width * 4
        var result = [UInt8](repeating: 0, count: stride * surface.height)
        result.withUnsafeMutableBytes { storage in
            surface.getBytes(storage.baseAddress!, bytesPerRow: stride,
                             from: MTLRegionMake2D(0, 0, surface.width, surface.height), mipmapLevel: 0)
        }
        return result
    }

    /// Draw with the shipping shader and no window. A Mac with a Metal device
    /// must compile the program. Headless runners without a GPU use the
    /// independent layout, selection, clip and atlas tests.
    @MainActor
    func testHiddenTextureReusesInkAcrossScrollAndNeverDrawsOverTheClip() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device.") }
        let loaded = await SceneMetalProgram.shared.value
        let program = try XCTUnwrap(loaded)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 352,
                                                                 height: 160, mipmapped: false)
        descriptor.usage = .renderTarget
        descriptor.storageMode = .shared
        let surface = try XCTUnwrap(program.device.makeTexture(descriptor: descriptor))
        let pass = SceneMetalPass(program: program)
        let first = label("ABCDÉ  👋🏽  こんにちは")
        let second = label("دردشة · Vapor · 42")
        let origin = CGPoint(x: 9, y: 7)
        let all = CGRect(x: 0, y: 0, width: 176, height: 80)
        let top = try XCTUnwrap(SceneMetalLine(line: first, origin: origin, clip: all, scale: 2, opacity: 1))
        let bottom = try XCTUnwrap(SceneMetalLine(line: second, origin: CGPoint(x: 9, y: 43), clip: all,
                                                 scale: 2, opacity: 1))
        XCTAssertNil(pass.submit([top, top], to: surface))
        let original = try await render(pass, [top, bottom], surface)
        XCTAssertEqual(pass.latest?.uploads, 2)
        XCTAssertEqual(pass.latest?.lines, 2)
        XCTAssertLessThanOrEqual(try XCTUnwrap(pass.latest).atlasBytes, 16 * 1024 * 1024)
        let crop = CGRect(x: 16, y: 18, width: 91, height: 13)
        let moved = try XCTUnwrap(SceneMetalLine(line: first, origin: CGPoint(x: 9, y: 11),
                                                clip: crop, scale: 2, opacity: 1))
        let shifted = try await render(pass, [moved], surface)
        XCTAssertEqual(pass.latest?.uploads, 0)
        XCTAssertEqual(pass.latest?.uploadBytes, 0)
        let count = surface.width * surface.height * 4
        guard original.count == count, shifted.count == count else { return XCTFail("Missing readback") }
        var expected = [UInt8](repeating: 0, count: count)
        let stride = surface.width * 4
        for y in 36..<62 {
            let row = (y * stride + 32 * 4)..<(y * stride + 214 * 4)
            let source = (row.lowerBound - 8 * stride)..<(row.upperBound - 8 * stride)
            expected.replaceSubrange(row, with: original[source])
        }
        XCTAssertTrue(expected == shifted)
        XCTAssertTrue(shifted.contains { $0 > 200 })
        XCTAssertTrue(original[(86 * stride)...].contains { $0 > 200 })
        let disabled = try XCTUnwrap(SceneMetalLine(line: first, origin: origin, clip: all, scale: 2, opacity: 0.52))
        let dimmed = try await render(pass, [disabled], surface)
        XCTAssertEqual(pass.latest?.uploads, 1)
        XCTAssertLessThanOrEqual(Int(try XCTUnwrap(dimmed.max())), 135)
        XCTAssertTrue(dimmed.contains { $0 > 90 })
        pass.discard()
        XCTAssertNil(pass.latest)
        let fresh = try await render(pass, [top, bottom], surface)
        XCTAssertTrue(fresh == original)
        XCTAssertEqual(pass.latest?.uploads, 2)
    }
}
