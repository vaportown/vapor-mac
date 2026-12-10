// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporMacCore

@MainActor
enum NativeModelDispatch {
    static func start(_ request: DispatchRequest, route: SessionModelPreference, endpoint: DaemonEndpoint,
                      run: ForumSessionTarget.CLIRunner = CloudHostLinker.runModelCLI) async throws -> DispatchResponse {
        guard endpoint == .defaultLocal, request.provider == nil else {
            throw VaporClientError.httpError(statusCode: 422, message: "Connect directly to Vapor on this Mac to use the model picker.")
        }
        var args = ["dispatch", "--choice", route.choice.rawValue]
        if route.ultra { args.append("--ultra") }
        args += ["--prompt-stdin", "--json"]
        if let project = request.project { args += ["--project", project] }
        if let cwd = request.cwd { args += ["--cwd", cwd] }
        if let host = request.hostId { args += ["--host", host] }
        let data = try await run(args, Data(request.prompt.utf8), endpoint)
        guard let result = try? JSONDecoder().decode(DispatchResponse.self, from: data) else {
            throw VaporClientError.requestTimedOut(.localDaemon)
        }
        return result
    }

    static func refusal(in data: Data) -> VaporClientError? {
        struct Refusal: Decodable { let status: Int; let error: String }
        guard data.count <= 2048, let reply = try? JSONDecoder().decode(Refusal.self, from: data),
              reply.status == 422, !reply.error.isEmpty, reply.error.utf8.count <= 256,
              reply.error.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return .httpError(statusCode: 422, message: reply.error)
    }
}
