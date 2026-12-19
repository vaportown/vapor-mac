// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CoreImage
import Foundation

/// The prebuilt iPhone replays pair each request with a fresh
/// simulator screenshot. No UI action continues while the host captures it.
enum QuestionFrame {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ reason: String) { description = reason }
    }

    /// simctl can return the portrait framebuffer without the rotation tag
    /// supplied by XCUIScreen. Store landscape checkpoints upright in the PNG.
    static func landscapeLeft(_ bytes: Data) throws -> Data {
        guard let image = CIImage(data: bytes) else { throw Failure("Invalid simulator frame.") }
        if image.extent.width > image.extent.height { return bytes }
        let rotated = image.oriented(.left)
        guard rotated.extent.width > rotated.extent.height,
              let png = CIContext(options: [.useSoftwareRenderer: true]).pngRepresentation(
                  of: rotated, format: .RGBA8, colorSpace: image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
              ) else { throw Failure("Could not rotate the landscape checkpoint.") }
        return png
    }

    static func request(_ name: String) throws -> Data? {
        let env = ProcessInfo.processInfo.environment
        guard let folder = env["VAPOR_QUESTION_FRAMES"] else { return nil }
        let root = URL(fileURLWithPath: folder, isDirectory: true)
        guard folder.hasPrefix("/"), let device = env["SIMULATOR_UDID"],
              UUID(uuidString: device) != nil, root.lastPathComponent == device else {
            throw Failure("The capture directory belongs to a different simulator.")
        }
        let nonce = UUID().uuidString
        let request = root.appendingPathComponent("request")
        let response = root.appendingPathComponent(nonce + ".png")
        let failed = root.appendingPathComponent("failed")
        let fm = FileManager.default
        guard ![request, response, failed].contains(where: { fm.fileExists(atPath: $0.path) }) else {
            throw Failure("The preceding frame did not finish cleanly.")
        }
        let data = try JSONEncoder().encode(["device": device, "name": name, "nonce": nonce])
        try data.write(to: request, options: .atomic)
        // The host gives the first simctl io command up to 90 seconds.
        // Hold the screen for its response plus a short handoff allowance.
        let first = name == "ios-question-review" || name == "ios-forum-image-copy"
            || name == "ios-turn-image-confirm" || name == "ios-access-retry"
            || name == "Shared tab on Studio" || name == "ios-layout-review"
            || name == "ios-notes-recovered"
        let seconds = first ? 95 : 50
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            guard !fm.fileExists(atPath: failed.path) else {
                throw Failure("The host could not capture \(name). See the simctl log.")
            }
            if fm.fileExists(atPath: response.path) {
                let bytes = try Data(contentsOf: response)
                guard bytes.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else {
                    throw Failure("Expected a PNG for \(name).")
                }
                return bytes
            }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        throw Failure("Timed out waiting \(seconds) seconds for \(name).")
    }
}
