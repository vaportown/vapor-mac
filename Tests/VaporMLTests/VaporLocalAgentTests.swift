// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporAgents
import XCTest
@testable import VaporML

final class VaporLocalAgentTests: XCTestCase, @unchecked Sendable {
    private struct Fixture {
        let store: ModelStore
        let manifest: ModelManifest
        let model: VaporLocalAgent.Model

        init() throws {
            store = ModelStore(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
            let bytes = Data("sample".utf8)
            let file = ModelFile(path: "weights", bytes: Int64(bytes.count), sha256: ModelArtifactStore.sha256Hex(bytes),
                                 url: URL(string: "https://example.invalid/weights")!)
            manifest = try ModelManifest(repository: "vendor/model", revision: String(repeating: "f", count: 40), files: [file])
            model = .init(id: "fixture", name: "Test model", parts: [manifest])
        }

        func stage() throws {
            let dir = try store.directory([".partial", "vapor-install", manifest.name], create: true)
            try Data("sample".utf8).write(to: dir.appendingPathComponent("weights"))
        }

        func remove() { try? FileManager.default.removeItem(at: store.root) }

        func agent(capacity: Int64 = 100,
                   complete: @escaping VaporLocalAgent.Completion = { _, _, _, _, _ in
                       XCTFail("This operation must not invoke the runtime.")
                       throw AgentError.generationFailed
                   }) -> VaporLocalAgent {
            VaporLocalAgent(store: store, model: model, capacity: { _ in capacity }, complete: complete)
        }
    }

    func testInventoryAndRejectedCallsLeaveAnEmptyStoreUntouched() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let agent = fixture.agent()
        let status = try await agent.status()
        XCTAssertEqual(status.state, .available)
        XCTAssertEqual(status.bytes, 6)
        do {
            _ = try await agent.generate(.init(system: "", user: "private", maxTokens: 40)) { _ in XCTFail() }
            XCTFail("A turn cannot prepare an absent model.")
        } catch AgentError.setupRequired {}
        do {
            _ = try await agent.generate(.init(system: "", user: "private", maxTokens: 0)) { _ in XCTFail() }
            XCTFail("Invalid prompts must fail before inference.")
        } catch AgentError.invalidRequest {}
        let constrained = fixture.agent(capacity: 5)
        let constrainedStatus = try await constrained.status()
        XCTAssertEqual(constrainedStatus.state, .insufficientSpace)
        do {
            try await constrained.prepare { _ in XCTFail("Storage check must precede transfer.") }
            XCTFail("Disk requirement was ignored.")
        } catch AgentError.insufficientSpace {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.store.root.path))
    }

    func testAppAndSDKSharePreparationSelfTestAndOrderedStreaming() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.stage()
        let agent = fixture.agent { request, id, store, native, write in
            XCTAssertNil(native)
            XCTAssertEqual(id, "fixture")
            XCTAssertEqual(request.modelId, id)
            XCTAssertNotNil(try store.verifiedEntry(for: fixture.manifest))
            write("First ")
            write("second")
            return "First second"
        }
        let client = AgentClient(local: agent)
        let (updates, progress) = AsyncStream<Double>.makeStream()
        try await client.prepare { progress.yield($0) }
        progress.finish()
        var values: [Double] = []
        for await value in updates { values.append(value) }
        XCTAssertEqual(values.first, 0)
        XCTAssertEqual(values.last, 1)
        XCTAssertEqual(values, values.sorted())
        let status = try await client.verifyLocal()
        XCTAssertEqual(status.state, .ready)
        let (stream, writer) = AsyncStream<String>.makeStream()
        let reply = try await client.complete(client.preview(text: "Two words.", using: .local)) { writer.yield($0) }
        writer.finish()
        var output = ""
        for await text in stream { output += text }
        XCTAssertEqual(reply.text, "First second")
        XCTAssertEqual(reply.text, output)
        XCTAssertTrue(reply.toolCalls.isEmpty)
    }

    func testEditorCanKeepTheCompactEnvelopeWhileOtherRequestsUseTypedTools() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.stage()
        let body = Data(#"""
        {"messages":[{"role":"user","content":"Set the playback rate to 1."}],
         "tools":[{"type":"function","function":{"name":"set_rate","parameters":{
             "type":"object","properties":{"rate":{"type":"integer"}},
             "required":["rate"],"additionalProperties":false}}}]}
        """#.utf8)
        for typed in [true, false] {
            let agent = fixture.agent { request, _, _, turn, write in
                XCTAssertEqual(turn != nil, typed)
                XCTAssertTrue(request.prompt.contains("set_rate"))
                let encoded = #"{"text":"","tool_calls":[{"name":"set_rate","arguments":{"rate":1}}]}"#
                write(encoded)
                return encoded
            }
            try await agent.prepare { _ in }
            let client = AgentClient(local: agent)
            let preview = try client.preview(body, using: .local, localToolFormat: typed ? .automatic : .structuredText)
            let reply = try await client.complete(preview) { _ in XCTFail("A proposal must not stream raw tool output.") }
            XCTAssertEqual(reply.toolCalls.map(\.name), ["set_rate"])
            XCTAssertEqual(reply.toolCalls.first?.arguments, #"{"rate":1}"#)
        }
    }

    func testBusyAndCancellationLeaveTheNextTurnAvailable() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.stage()
        let begun = expectation(description: "Entered generation")
        let agent = fixture.agent { request, _, _, _, _ in
            if request.prompt == "wait" {
                begun.fulfill()
                try await Task.sleep(for: .seconds(3))
            }
            return "Done"
        }
        try await agent.prepare { _ in }
        let first = Task {
            try await agent.generate(.init(system: "", user: "wait", maxTokens: 24)) { _ in }
        }
        await fulfillment(of: [begun], timeout: 1)
        let status = try await agent.status()
        XCTAssertEqual(status.state, .busy)
        do {
            _ = try await agent.generate(.init(system: "", user: "second", maxTokens: 24)) { _ in }
            XCTFail("Two clients cannot own the GPU at once.")
        } catch AgentError.busy {}
        first.cancel()
        do { _ = try await first.value; XCTFail("A stopped turn cannot report success.") }
        catch is CancellationError {}
        let answer = try await agent.generate(.init(system: "", user: "again", maxTokens: 24)) { _ in }
        XCTAssertEqual(answer, "Done")
    }

    func testSameLengthDamageRequiresAnExplicitRepair() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.stage()
        let agent = fixture.agent { _, _, store, _, _ in
            _ = try store.verifiedEntry(for: fixture.manifest)
            return "Done"
        }
        try await agent.prepare { _ in }
        let installed = try XCTUnwrap(fixture.store.installedEntry(for: fixture.manifest))
        try Data("broken".utf8).write(to: installed.appendingPathComponent("weights"))
        let prompt = LocalAgentPrompt(system: "", user: "check", maxTokens: 5)
        do {
            _ = try await agent.generate(prompt) { _ in XCTFail() }
            XCTFail("Never serve a modified model.")
        } catch AgentError.setupRequired {}
        let status = try await agent.status()
        XCTAssertEqual(status.state, .damaged)
        let desktop = fixture.agent()
        let initial = try await desktop.status()
        XCTAssertEqual(initial.state, .ready)
        let other = LocalAgentStatus(modelID: "other", displayName: status.displayName, bytes: status.bytes, state: .damaged)
        do {
            try await desktop.prepare(repairing: other) { _ in XCTFail() }
            XCTFail("Approval for another model must not start a transfer.")
        } catch AgentError.setupRequired {}
        try fixture.stage()
        try await desktop.prepare(repairing: status) { _ in }
        let repaired = try await agent.status()
        XCTAssertEqual(repaired.state, .ready)
        let result = try await agent.generate(prompt) { _ in }
        XCTAssertEqual(result, "Done")
    }

    func testSelectionUsesPinnedFilesAtSupportedMemoryTiers() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        func selected(_ ram: UInt64) throws -> VaporLocalAgent.Model? {
            try .select(hardware: .init(physicalMemoryBytes: ram << 30, isIOS: false), store: fixture.store)
        }
        XCTAssertNil(try selected(4))
        let small = try XCTUnwrap(selected(8))
        let regular = try XCTUnwrap(selected(16))
        XCTAssertEqual(small.id, "gemma-4-e2b")
        XCTAssertEqual(regular.id, small.id)
        XCTAssertEqual(try selected(32)?.id, small.id)
        XCTAssertEqual(try selected(128)?.id, small.id)
        XCTAssertEqual(regular.bytes, 3_583_086_498)
        XCTAssertTrue(regular.parts.flatMap(\.files).allSatisfy { $0.url.host == "huggingface.co" })
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.store.root.path))
    }

    func testRecognizedLargerModelKeepsItsRepairIdentity() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let manifest = try XCTUnwrap(NativeModelCatalog.manifests()["gemma-4-e4b"])
        let entries = try fixture.store.directory([".entries"], create: true)
        let receipt = entries.appendingPathComponent(manifest.name + ".json")
        _ = try fixture.store.directory([manifest.name], create: true)
        try JSONEncoder().encode(manifest).write(to: receipt)
        let existing = try VaporLocalAgent.Model.select(hardware: .init(physicalMemoryBytes: 16 << 30, isIOS: false),
                                                       store: fixture.store)
        XCTAssertEqual(existing?.id, "gemma-4-e4b")
        XCTAssertEqual(existing?.name, "Gemma 4 E4B (experimental)")
        XCTAssertEqual(existing?.installation(in: fixture.store), .damaged)
        let small = try VaporLocalAgent.Model.select(hardware: .init(physicalMemoryBytes: 8 << 30, isIOS: false),
                                                    store: fixture.store)
        XCTAssertEqual(small?.id, "gemma-4-e2b")
    }

    func testSmallChatModelsLeaveMemoryForPrefillAndMetal() throws {
        let catalog = try NativeModelCatalog.manifests()
        for id in ["gemma-4-e2b", "gemma-4-e4b"] {
            let model = try XCTUnwrap(catalog[id])
            let bytes = model.files.reduce(UInt64(0)) { $0 + UInt64($1.bytes) }
            let required = bytes + (1 << 30)
            XCTAssertFalse(LocalLLMRouter.canColdLoad(id, manifest: model, chat: true, available: required - 1))
            XCTAssertTrue(LocalLLMRouter.canColdLoad(id, manifest: model, chat: true, available: required))
        }
    }
}
