// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import CoreImage
import Foundation

/// Each prebuilt replay waits for its own screenshot, schedule switch,
/// or notification launch. An app action never counts as an image.
enum QuestionFrame {
    struct UnconfirmedSwitch: Error {}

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

    private static func destination() throws -> URL? {
        let env = ProcessInfo.processInfo.environment
        guard let folder = env["VAPOR_QUESTION_FRAMES"] else { return nil }
        let root = URL(fileURLWithPath: folder, isDirectory: true)
        guard folder.hasPrefix("/"), let device = env["SIMULATOR_UDID"],
              UUID(uuidString: device) != nil, root.lastPathComponent == device else {
            throw Failure("The capture directory belongs to a different simulator.")
        }
        return root
    }

    // XCTest still runs the next method after a failed assertion. Let it
    // collect its own screens without completing a preceding method's group.
    static func endGroup(startingAt name: String) throws {
        guard let root = try destination() else { return }
        try Data(name.utf8).write(to: root.appendingPathComponent("finished"), options: .atomic)
    }

    static func request(_ name: String) throws -> Data? {
        guard let root = try destination() else { return nil }
        if name == "ios-interval-background",
           !FileManager.default.fileExists(atPath: root.appendingPathComponent("schedule-switch").path) {
            return nil
        }
        if name == "ios-alert-launch",
           !FileManager.default.fileExists(atPath: root.appendingPathComponent("alert-launch").path) {
            return nil
        }
        return try capture(name, device: root.lastPathComponent, in: root, now: { ContinuousClock.now }) {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        }
    }

    static func capture(_ name: String, device: String, in root: URL,
                        now: () -> ContinuousClock.Instant, pause: () throws -> Void) throws -> Data {
        let nonce = UUID().uuidString
        let request = root.appendingPathComponent("request")
        let accepted = root.appendingPathComponent(nonce + ".accepted")
        let switching = name == "ios-interval-background" || name == "ios-alert-launch"
        let response = root.appendingPathComponent(nonce + (switching ? ".activated" : ".png"))
        let unconfirmed = root.appendingPathComponent(nonce + ".unconfirmed")
        let failed = root.appendingPathComponent("failed")
        let fm = FileManager.default
        guard ![request, accepted, response, unconfirmed, failed].contains(where: { fm.fileExists(atPath: $0.path) }) else {
            throw Failure("The preceding frame did not finish cleanly.")
        }
        let data = try JSONEncoder().encode(["device": device, "name": name, "nonce": nonce])
        try data.write(to: request, options: .atomic)
        // A missing acknowledgment still fails sooner after the first frame.
        let first = name == "ios-question-review" || name == "ios-forum-image-copy"
            || name == "ios-turn-image-confirm" || name == "ios-access-retry"
            || name == "Shared tab on Studio" || name == "ios-layout-review"
            || name == "ios-notes-recovered" || name == "ios-interval-draft"
        let start = now()
        var deadline = start + .seconds(first ? 95 : 50)
        let latest = start + .seconds(125)
        var acknowledged = false
        while true {
            // XCTest can be descheduled until after a timely host capture.
            // Inspect the result on this wake before deciding to wait again.
            let observed = now()
            guard !fm.fileExists(atPath: failed.path) else {
                throw Failure("The host could not capture \(name). See the simctl log.")
            }
            let ready = fm.fileExists(atPath: response.path)
            let unavailable = switching && fm.fileExists(atPath: unconfirmed.path)
            if ready || unavailable || (!acknowledged && observed < deadline && fm.fileExists(atPath: accepted.path)) {
                guard (try? Data(contentsOf: accepted)) == data else {
                    throw Failure("The host did not acknowledge this request for \(name).")
                }
                if unavailable {
                    guard !ready, (try? Data(contentsOf: unconfirmed)) == data else {
                        throw Failure("Wrong simulator switch receipt.")
                    }
                    throw UnconfirmedSwitch()
                }
                if ready {
                    let bytes = try Data(contentsOf: response)
                    if switching {
                        guard bytes == data else { throw Failure("Wrong simulator switch receipt.") }
                        return bytes
                    }
                    guard bytes.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else {
                        throw Failure("Expected a PNG for \(name).")
                    }
                    return bytes
                }
                // One held screenshot can take 120 seconds. Keep five seconds
                // for delivery and the original 125-second cap from the request.
                // Switching apps keeps its shorter command deadline.
                acknowledged = true
                deadline = switching ? min(latest, observed + .seconds(95)) : latest
            }
            guard observed < deadline else {
                throw Failure("Timed out waiting for \(name). Host acknowledged: \(acknowledged).")
            }
            try pause()
        }
    }
}
