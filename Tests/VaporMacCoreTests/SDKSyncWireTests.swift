// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS) && canImport(VaporCoreBindings)
import Foundation
import VaporCoreBindings
import XCTest

final class SDKSyncWireTests: XCTestCase {
    @MainActor
    func testShippedSDKBlanksQueuedSessionTextAndBothFacetCarriers() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = directory.appendingPathComponent("replica.sqlite")
        let replica = try SurfaceReplica.open(deviceId: "fixture-device", path: database.path)
        let fixture = try XCTUnwrap(Bundle.module.url(forResource: "replica-session-wire", withExtension: "py", subdirectory: "Fixtures"))
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [fixture.path, database.path]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        defer {
            try? input.fileHandleForWriting.close()
            process.waitUntilExit()
        }
        let ready = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let port = try XCTUnwrap(UInt16(ready))
        let endpoint = "http://127.0.0.1:\(port)"
        // Bind the empty replica to its synthetic account before inserting an older
        // client's pending ops into that account's outbox.
        let bind = try await replica.synchronize(endpoint: endpoint, bearer: "fixture-only")
        XCTAssertEqual(bind.status, 200)
        XCTAssertNil(bind.writeError)
        try input.fileHandleForWriting.write(contentsOf: Data("seed\n".utf8))
        XCTAssertEqual(String(decoding: output.fileHandleForReading.availableData, as: UTF8.self), "seeded\n")
        let result = try await replica.synchronize(endpoint: endpoint, bearer: "fixture-only")
        XCTAssertEqual(result.status, 200)
        XCTAssertNil(result.writeError)
        let wire = try Data(contentsOf: directory.appendingPathComponent("push.json"))
        let ops = try XCTUnwrap(JSONSerialization.jsonObject(with: wire) as? [[String: Any]])
        XCTAssertEqual(ops.count, 2)
        let session = try XCTUnwrap(ops.first { $0["table"] as? String == "core_tasks" }?["envelope"] as? [String: Any])
        XCTAssertEqual(session["title"] as? String, "Session on another computer")
        for field in ["prompt", "cwd", "project", "headline", "rex_session"] {
            XCTAssertEqual(session[field] as? String, "", field)
        }
        let facets = try XCTUnwrap(session["facets"] as? [String: [String: String]])
        XCTAssertEqual(facets["example/notes"], [:])
        let separate = try XCTUnwrap(ops.first { $0["table"] as? String == "core_record_facets" }?["envelope"] as? [String: Any])
        XCTAssertEqual(separate["value"] as? [String: String], [:])
        XCTAssertFalse(String(decoding: wire, as: UTF8.self).contains("private-fixture"))
    }
}
#endif
