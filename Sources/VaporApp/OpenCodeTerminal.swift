// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import Observation
import VaporMacCore

/// Only a person in local Settings can open a terminal. The CLI presents
/// the project, model, permission and payment decisions in that terminal.
enum OpenCodeTerminal {
    enum Command: Sendable {
        case help
        case open(OpenCodeSource, NearbyFolder.Root)

        var arguments: [String] {
            switch self {
            case .help: ["opencode", "--help"]
            case .open(let source, _): ["opencode", "setup", source == .local ? "local" : "auto", "--json"]
            }
        }

        var project: NearbyFolder.Root? {
            guard case .open(_, let project) = self else { return nil }
            return project
        }
    }

    enum Status: String {
        case requested, blocked, busy, unconfirmed
        case reviewRequired = "review_required"
        case outsideSession, changed, manual

        /// Version 1 writes a fixed, compact line. Unknown or duplicated
        /// fields, a different service or extra output cannot confirm a launch.
        static func read(_ data: Data, for source: OpenCodeSource) -> Self {
            let service = source == .local ? "ollama" : "openrouter"
            let statuses: [Self] = source == .local ? [.requested, .blocked] : [.requested, .blocked, .busy, .reviewRequired]
            return statuses.first { status in
                let line = "{\"version\":1,\"source\":\"\(service)\",\"status\":\"\(status.rawValue)\"}\n"
                return data == Data(line.utf8)
            } ?? .unconfirmed
        }
    }

    // A pre-handoff CLI can exit successfully after printing a refusal.
    // Help leaves the wallet closed and takes no project or prompt.
    private static func supported(_ help: Data) -> Bool {
        guard let text = String(data: help, encoding: .utf8) else { return false }
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        return ["setup local --json ", "setup auto --json "].allSatisfy { prefix in
            lines.contains { $0.hasPrefix(prefix) }
        }
    }

    @concurrent static func inspect(_ url: URL) async throws -> NearbyFolder.Root {
        try Task.checkCancellation()
        let root = try NearbyFolder.Root.selected(url)
        guard !root.identity.isEmpty,
              url.pathComponents.dropFirst().allSatisfy({ !$0.unicodeScalars.contains { scalar in
                  switch scalar.properties.generalCategory {
                  case .control, .format, .lineSeparator, .paragraphSeparator: true
                  default: false
                  }
              } }) else { throw CocoaError(.fileReadNoPermission) }
        return root
    }

    @concurrent static func locate() async throws -> String { try CloudHostLinker.installedCLI() }

    typealias Run = @MainActor (String, Command) async throws -> Data

    // spec[impl ui.button.effect] spec[ref routing.filter.extra-billing]
    @MainActor static func open(_ source: OpenCodeSource, in project: NearbyFolder.Root,
                                current: () -> Bool,
                                authorize: () throws -> Void = { try CloudHostLinker.requirePerson() },
                                locate: () async throws -> String = OpenCodeTerminal.locate,
                                run: Run = CloudHostLinker.runOpenCode) async -> Status {
        guard current(), !Task.isCancelled else { return .changed }
        do { try authorize() } catch { return .outsideSession }
        guard let executable = try? await locate() else { return .manual }
        guard current(), !Task.isCancelled else { return .changed }
        guard let help = try? await run(executable, .help), supported(help) else { return .manual }
        guard current(), !Task.isCancelled,
              let checked = try? await inspect(project.url), checked.identity == project.identity,
              current(), !Task.isCancelled else { return .changed }
        do { try authorize() } catch { return .outsideSession }
        // After this call the terminal may already exist even on a timeout.
        // Never repeat the command or substitute a different source.
        guard let response = try? await run(executable, .open(source, checked)),
              current(), !Task.isCancelled else { return .unconfirmed }
        return Status.read(response, for: source)
    }
}

/// Terminal belongs to this Mac, even when the initiating window or
/// connection goes away. Keep no folder, command, account or host here.
@MainActor
@Observable
final class OpenCodeHandoff {
    enum State: Equatable {
        case ready, waiting, check(UUID)
    }

    private(set) var state: State = .ready

    var needsCheck: Bool {
        if case .check = state { return true }
        return false
    }

    // Settle before discarding a stale view's reply. The launcher distinguishes
    // a cancelled preflight from losing contact after an actual setup request.
    func request(current: () -> Bool, launch: () async -> OpenCodeTerminal.Status) async -> OpenCodeTerminal.Status? {
        guard state == .ready, current(), !Task.isCancelled else { return nil }
        state = .waiting
        let result = await launch()
        let visible = current() && !Task.isCancelled
        if result == .unconfirmed || (result == .requested && !visible) {
            state = .check(UUID())
            return nil
        }
        state = .ready
        return visible ? result : nil
    }

    func acknowledge(_ request: UUID) {
        guard state == .check(request) else { return }
        state = .ready
    }
}
