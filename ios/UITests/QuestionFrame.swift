// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// The prebuilt detail and media replays pair each request with a fresh
/// simulator screenshot. No UI action continues while the host captures it.
enum QuestionFrame {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ reason: String) { description = reason }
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
        let first = name == "ios-question-review" || name == "ios-forum-image-copy" || name == "ios-turn-image-confirm"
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
