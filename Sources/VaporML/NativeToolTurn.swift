// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import MLXLMCommon

/// Translate only tool turns that passed the SDK's request and schema checks.
/// No dispatch handler is installed. The host validates and reviews proposals.
struct NativeToolTurn: Sendable {
    enum Failure: Error { case invalidRequest, invalidResponse }

    let system: String
    let messages: [Chat.Message]
    let tools: [ToolSpec]

    private struct Request: Decodable {
        struct Message: Decodable {
            struct Call: Decodable {
                struct Function: Decodable {
                    let name: String
                    let arguments: String
                }
                let id: String
                let function: Function
            }

            let role: String
            let content: String?
            let tool_calls: [Call]?
            let tool_call_id: String?
        }

        let messages: [Message]
        let tools: [[String: JSONValue]]
    }

    init(system: String, user: String) throws {
        let request = try JSONDecoder().decode(Request.self, from: Data(user.utf8))
        guard !request.tools.isEmpty, request.messages.first?.role == "user" else { throw Failure.invalidRequest }
        self.system = system
        self.tools = request.tools.map { $0.mapValues(Self.template) }
        var names = [String: String]()
        self.messages = try request.messages.map { row in
            switch row.role {
            case "user":
                return .user(row.content ?? "")
            case "assistant":
                let calls = try row.tool_calls?.map { call in
                    names[call.id] = call.function.name
                    let args = try JSONDecoder().decode([String: JSONValue].self, from: Data(call.function.arguments.utf8))
                    return ToolCall(function: .init(name: call.function.name, arguments: args), id: call.id)
                }
                return .assistant(row.content ?? "", toolCalls: calls)
            case "tool":
                guard let id = row.tool_call_id, let name = names.removeValue(forKey: id) else {
                    throw Failure.invalidRequest
                }
                return .tool(row.content ?? "", id: id, name: name)
            default:
                throw Failure.invalidRequest
            }
        }
        guard names.isEmpty else { throw Failure.invalidRequest }
    }

    private static func template(_ value: JSONValue) -> any Sendable {
        switch value {
        case .null: return (any Sendable)?.none
        case .bool(let flag): return flag
        case .int(let integer): return integer
        case .double(let number): return number
        case .string(let text): return text
        case .array(let values): return values.map(template)
        case .object(let fields): return fields.mapValues(template)
        }
    }

    /// An invalid call invalidates the entire turn. Raw tool-like text can
    /// never turn into a file operation, even when the model omits its markers.
    struct Reply: Encodable {
        private var text = ""
        private var tool_calls: [ToolCall.Function] = []

        mutating func append(_ event: Generation) throws {
            switch event {
            case .chunk(let part):
                text += part
            case .toolCall(let call):
                guard tool_calls.count < 64 else { throw Failure.invalidResponse }
                tool_calls.append(call.function)
            case .rejectedToolCall:
                throw Failure.invalidResponse
            case .info(let info):
                guard info.stopReason == .stop, info.rejectedToolCallCount == 0 else { throw Failure.invalidResponse }
            case .reasoning, .steering:
                break
            }
        }

        func encoded() throws -> String {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !tool_calls.isEmpty || !value.isEmpty, !value.hasPrefix("call:"),
                  !value.contains("<|tool_call>"), !value.contains("<tool_call>"),
                  !value.contains("[TOOL_CALLS]"), !value.contains("\"tool_calls\"") else {
                throw Failure.invalidResponse
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(self)
            guard data.count <= 131_072 else { throw Failure.invalidResponse }
            return String(decoding: data, as: UTF8.self)
        }
    }
}
