// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest

/// An interactive UI driver for design iteration. It is not a regression test: it idles until told to quit.
///
/// Run it with `scripts/ios-drive.sh start`, then send commands with `scripts/ios-drive.sh send '<json>'`.
/// Commands are JSON files named `NNNN.json` in `$VAPOR_DRIVE_DIR/in`; each gets `NNNN.json` in `out` with
/// `{"ok": bool, "detail": string}`. Screenshots land in `$VAPOR_DRIVE_DIR/shots`.
///
///   {"op":"launch"}                       start (or restart) the app, keeping its data
///   {"op":"tap","label":"Pool"}           tap by accessibility label or identifier
///   {"op":"tapAt","x":0.5,"y":0.9}        tap at a fraction of the screen
///   {"op":"type","text":"hello"}          type into the focused field
///   {"op":"swipe","dir":"up"}             swipe the app window up, down, left or right
///   {"op":"shot","name":"sessions"}       screenshot to shots/sessions.png
///   {"op":"dump","name":"tree"}           write the accessibility tree to shots/tree.txt
///   {"op":"wait","seconds":2}
///   {"op":"quit"}
@MainActor
final class VaporDriver: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        app = XCUIApplication()
        continueAfterFailure = true
        executionTimeAllowance = 4 * 60 * 60
    }

    func testDrive() throws {
        guard let root = ProcessInfo.processInfo.environment["VAPOR_DRIVE_DIR"] else {
            throw XCTSkip("Set VAPOR_DRIVE_DIR (through TEST_RUNNER_VAPOR_DRIVE_DIR) to drive the app.")
        }
        let base = URL(fileURLWithPath: root)
        let fm = FileManager.default
        for sub in ["in", "out", "shots"] { try fm.createDirectory(at: base.appendingPathComponent(sub), withIntermediateDirectories: true) }
        try Data("ready".utf8).write(to: base.appendingPathComponent("ready"))
        var done = Set<String>()
        let idle = Date().addingTimeInterval(3 * 60 * 60)
        while Date() < idle {
            let names = (try? fm.contentsOfDirectory(atPath: base.appendingPathComponent("in").path))?.sorted() ?? []
            for name in names where name.hasSuffix(".json") && !done.contains(name) {
                done.insert(name)
                let data = try Data(contentsOf: base.appendingPathComponent("in/\(name)"))
                let command = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
                let (ok, detail) = run(command, shots: base.appendingPathComponent("shots"))
                let reply: [String: Any] = ["ok": ok, "detail": detail]
                try JSONSerialization.data(withJSONObject: reply).write(to: base.appendingPathComponent("out/\(name)"))
                if command["op"] as? String == "quit" { return }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
    }

    private func run(_ c: [String: Any], shots: URL) -> (Bool, String) {
        switch c["op"] as? String ?? "" {
        case "launch":
            app = XCUIApplication()
            app.launch()
            return (app.wait(for: .runningForeground, timeout: 20), "launched")
        case "tap":
            guard let label = c["label"] as? String else { return (false, "missing label") }
            let match = app.descendants(matching: .any)
                .matching(NSPredicate(format: "label == %@ OR identifier == %@", label, label)).firstMatch
            guard match.waitForExistence(timeout: 6) else { return (false, "no element '\(label)'") }
            if match.isHittable { match.tap() } else { match.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
            return (true, "tapped \(label)")
        case "tapAt":
            let x = c["x"] as? Double ?? 0.5, y = c["y"] as? Double ?? 0.5
            app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)).tap()
            return (true, "tapped \(x),\(y)")
        case "type":
            app.typeText(c["text"] as? String ?? "")
            return (true, "typed")
        case "swipe":
            switch c["dir"] as? String ?? "up" {
            case "down": app.swipeDown()
            case "left": app.swipeLeft()
            case "right": app.swipeRight()
            default: app.swipeUp()
            }
            return (true, "swiped")
        case "shot":
            let name = (c["name"] as? String ?? "shot").replacingOccurrences(of: "/", with: "-")
            let png = XCUIScreen.main.screenshot().pngRepresentation
            do { try png.write(to: shots.appendingPathComponent("\(name).png")) } catch { return (false, "\(error)") }
            return (true, "shots/\(name).png")
        case "dump":
            let name = (c["name"] as? String ?? "tree").replacingOccurrences(of: "/", with: "-")
            try? app.debugDescription.write(to: shots.appendingPathComponent("\(name).txt"), atomically: true, encoding: .utf8)
            return (true, "shots/\(name).txt")
        case "wait":
            RunLoop.current.run(until: Date().addingTimeInterval(c["seconds"] as? Double ?? 1))
            return (true, "waited")
        case "quit": return (true, "bye")
        default: return (false, "unknown op")
        }
    }
}
