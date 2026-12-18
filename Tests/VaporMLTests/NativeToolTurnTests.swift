// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import MLXLMCommon
import VaporAgents
import XCTest
@testable import VaporML

/// Exercise the pinned Gemma parser and the SDK's decoder without loading weights.
private actor ParsedToolBackend: LocalAgentBackend {
    let chunks: [String]
    private(set) var requests: [LocalAgentPrompt] = []

    init(_ chunks: [String]) { self.chunks = chunks }

    func status() -> LocalAgentStatus {
        LocalAgentStatus(modelID: "fixture", displayName: "Test", bytes: 0, state: .ready)
    }

    func prepare(progress: @escaping @Sendable (Double) -> Void) throws {
        XCTFail("A tool request cannot install a model.")
    }

    func generate(_ prompt: LocalAgentPrompt, onText: @escaping @Sendable (String) -> Void) throws -> String {
        try prompt.validate()
        requests.append(prompt)
        let native = try NativeToolTurn(system: XCTUnwrap(prompt.nativeSystem), user: prompt.user)
        let parser = ToolCallProcessor(format: .gemma4, tools: native.tools)
        var reply = NativeToolTurn.Reply()
        for chunk in chunks {
            if let text = parser.processChunk(chunk) { try reply.append(.chunk(text)) }
        }
        parser.processEOS()
        for call in parser.drainToolCalls() { try reply.append(.toolCall(call)) }
        for problem in parser.drainRejectedToolCalls() { try reply.append(.rejectedToolCall(problem)) }
        let encoded = try reply.encoded()
        onText(encoded)
        return encoded
    }
}

final class NativeToolTurnTests: XCTestCase, @unchecked Sendable {
    private func request() throws -> Data {
        let properties = ["path": ["type": "string"]]
        let schema: [String: Any] = ["type": "object", "properties": properties, "required": ["path"],
                                     "additionalProperties": false]
        let spec: [String: Any] = ["type": "function", "function": ["name": "read_file", "parameters": schema]]
        return try JSONSerialization.data(withJSONObject: [
            "messages": [["role": "system", "content": "Review the project."],
                         ["role": "user", "content": "Read the code."]],
            "tools": [spec]
        ])
    }

    func testDeclaredGemmaCallRoundTripsAsAProposalWithoutStreamingUnvalidatedText() async throws {
        let backend = ParsedToolBackend(["<|tool_", "call>call:read_file{path:<|\"|>Main.swift<|\"|>}", "<tool_call|>"])
        let client = AgentClient(local: backend)
        let reply = try await client.complete(client.preview(try request(), using: .local)) { delta in
            XCTFail("The model's tool protocol must not reach chat as a text delta (\(delta.count) characters).")
        }
        let request = await backend.requests.first
        let prompt = try XCTUnwrap(request)
        XCTAssertTrue(prompt.nativeSystem?.contains("Review the project.") == true)
        XCTAssertFalse(try XCTUnwrap(prompt.nativeSystem).contains("Reply with exactly one JSON object"))
        XCTAssertEqual(reply.toolCalls.map(\.name), ["read_file"])
        XCTAssertEqual(try reply.toolCalls.first?.decode([String: String].self), ["path": "Main.swift"])
    }

    func testWrongNameIncompleteCallsAndUnframedInvocationsNeverBecomeActions() async throws {
        for chunk in ["<|tool_call>call:other{}<tool_call|>", "<|tool_call>call:read_file{", "call:read_file{path:Main.swift}"] {
            let client = AgentClient(local: ParsedToolBackend([chunk]))
            do {
                _ = try await client.complete(client.preview(try request(), using: .local))
                XCTFail("An invalid or unapproved operation reached the host.")
            } catch NativeToolTurn.Failure.invalidResponse {}
        }
        var reply = NativeToolTurn.Reply()
        XCTAssertThrowsError(try reply.append(.info(.init(promptTokenCount: 1, generationTokenCount: 1,
                                                         promptTime: 0, generationTime: 0, stopReason: .length))))
        let prompt = LocalAgentPrompt(system: "", user: String(decoding: try request(), as: UTF8.self), maxTokens: 32)
        XCTAssertNil(prompt.nativeSystem, "Pasting tool specs into a chat must leave it in text mode.")
    }

    func testNativeHistoryPreservesTypedAssistantCallsAndToolResultNames() throws {
        let request = try XCTUnwrap(JSONSerialization.jsonObject(with: request()) as? [String: Any])
        let call: [String: Any] = [
            "id": "selection", "type": "function",
            "function": ["name": "read_file", "arguments": #"{"path":"Main.swift"}"#]
        ]
        let messages: [[String: Any]] = [
            ["role": "user", "content": "Read it."],
            ["role": "assistant", "tool_calls": [call]],
            ["role": "tool", "tool_call_id": "selection", "content": "let count = 7"]
        ]
        let json = try JSONSerialization.data(withJSONObject: ["messages": messages, "tools": try XCTUnwrap(request["tools"])])
        let turn = try NativeToolTurn(system: "Review", user: String(decoding: json, as: UTF8.self))
        XCTAssertEqual(turn.messages.map(\.role), [.user, .assistant, .tool])
        let output = DefaultMessageGenerator().generate(messages: turn.messages)
        XCTAssertEqual(output.last?["name"] as? String, "read_file")
        XCTAssertEqual(output.last?["tool_call_id"] as? String, "selection")
        XCTAssertEqual(output.last?["content"] as? String, "let count = 7")
    }
}
