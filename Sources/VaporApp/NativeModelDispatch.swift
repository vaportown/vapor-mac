// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporMacCore

@MainActor
enum NativeModelDispatch {
    enum StartError: LocalizedError, Equatable {
        case insideSession
        case unconfirmed

        var errorDescription: String? {
            switch self {
            case .insideSession:
                return "Vapor opened from a session. Quit Vapor, reopen it from Applications, and retry."
            case .unconfirmed:
                return "The Vapor CLI could not confirm the launch. Check the session list before sending again."
            }
        }
    }

    enum Receipt {
        case start(String)
        case check(String)
    }

    static func start(_ request: DispatchRequest, endpoint: DaemonEndpoint,
                      personPrompt: Bool = false,
                      receipt: Receipt? = nil, run: ForumSessionTarget.CLIRunner = CloudHostLinker.runModelCLI) async throws -> DispatchResponse {
        guard endpoint == .defaultLocal else {
            throw VaporClientError.httpError(statusCode: 422, message: "Connect directly to Vapor on this Mac to use the model picker.")
        }
        guard request.capture == nil else { throw StartError.unconfirmed }
        var args = ["dispatch"]
        if let provider = request.provider {
            guard let name = provider.localLaunchArgument, request.route == nil, receipt != nil else {
                throw StartError.unconfirmed
            }
            args += ["--provider", name]
        } else {
            guard let route = request.route else { throw StartError.unconfirmed }
            args += ["--choice", route.choice.rawValue]
            if route.ultra { args.append("--ultra") }
        }
        args += ["--prompt-stdin", "--json"]
        if let project = request.project { args += ["--project", project] }
        if let cwd = request.cwd { args += ["--cwd", cwd] }
        if let host = request.hostId { args += ["--host", host] }
        if let receipt {
            let id: String
            switch receipt {
            case .start(let key), .check(let key): id = key
            }
            guard PendingDispatch.isValidLaunchID(id, on: request.hostId) else {
                throw StartError.unconfirmed
            }
            args += ["--request-id", id]
            if case .check = receipt { args.append("--check-receipt") }
        }
        if personPrompt, request.hostId?.isEmpty == false, request.prompt.contains("://"), !args.contains("--check-receipt") {
            args.append("--person-prompt")
        }
        let data = try await run(args, Data(request.prompt.utf8), endpoint)
        guard let result = try? JSONDecoder().decode(DispatchResponse.self, from: data),
              result.confirmsLaunch(on: request.hostId),
              receipt == nil || confirmsReceipt(result.task, prompt: request.prompt) else {
            throw StartError.unconfirmed
        }
        return result
    }

    // The CLI checks the request ID and action before returning the session.
    // A row can precede the pane, and a running session can change providers.
    // spec[impl writing.send.reconcile]
    private static func confirmsReceipt(_ task: TaskRecord, prompt: String) -> Bool {
        (task.origin ?? .dispatch) == .dispatch && task.prompt.utf8.elementsEqual(prompt.utf8)
            && usableLaunchID(task.id) && (usableLaunchID(task.rexBlock) || usableLaunchID(task.sessionId))
    }

    private static func usableLaunchID(_ id: String?) -> Bool {
        guard let scalars = id?.unicodeScalars, let first = scalars.first, let last = scalars.last,
              !first.properties.isWhitespace, !last.properties.isWhitespace else { return false }
        return !scalars.contains { $0.properties.generalCategory == .control }
    }

    static func refusal(in data: Data) -> VaporClientError? {
        struct Refusal: Decodable { let status: Int; let error: String }
        guard data.count <= 2048, let reply = try? JSONDecoder().decode(Refusal.self, from: data),
              !reply.error.isEmpty, reply.error.utf8.count <= 256,
              reply.error.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        switch reply.status {
        case 401, 403:
            return .httpError(statusCode: reply.status, message: "Vapor could not verify permission to start a session. Check the local host in Settings.")
        case 422:
            return .httpError(statusCode: 422, message: reply.error)
        default:
            return nil
        }
    }
}
