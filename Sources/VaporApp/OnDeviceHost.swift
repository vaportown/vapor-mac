// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporAgents
import VaporML

/// Vapor and tools opened before Vapor share one resident model. The process that
/// holds the private socket generates replies. Only the desktop app offers setup.
actor OnDeviceHost {
    private let backend: any LocalAgentBackend
    private let direct: AgentClient
    private var server: LocalAgentServer?

    init(backend: any LocalAgentBackend = VaporLocalAgent()) {
        self.backend = backend
        self.direct = AgentClient(local: backend)
    }

    static func acceptsSetup(_ urls: [URL]) -> Bool {
        urls.count == 1 && urls.first?.absoluteString == AgentClient.localSetupURL.absoluteString
    }

    static var supportsSharing: Bool {
        Bundle.main.object(forInfoDictionaryKey: "VaporAgentsProtocolVersion") as? Int == AgentClient.protocolVersion
            && LocalAgentServer.canServeSignedClients
    }

    /// An app opened by a wrapped session may inherit session credentials.
    /// Leave them untouched and do not turn that process into a shared listener.
    @MainActor
    static func permitsListener(hasVariable: (String) -> Bool = { getenv($0) != nil }) -> Bool {
        do {
            try CloudHostLinker.requirePerson(hasVariable: hasVariable)
            return true
        } catch { return false }
    }

    /// Run before NSApplication, the daemon, telemetry, account discovery, or the updater starts.
    @MainActor
    static func serveUntilIdle() -> Never {
        guard permitsListener(), supportsSharing else { exit(69) }
        let server = LocalAgentServer(backend: VaporLocalAgent())
        do { try server.start() }
        catch AgentError.busy { exit(0) }
        catch { exit(69) }
        Task.detached(priority: .background) {
            repeat {
                do { try await Task.sleep(for: .seconds(15)) }
                catch { server.stop(); exit(0) }
            } while !server.stopIfIdle(for: ModelArtifactStore.defaultIdleEvictionInterval)
            exit(0)
        }
        dispatchMain()
    }

    func startSharing() async {
        guard await Self.permitsListener(), Self.supportsSharing else { return }
        server = LocalAgentServer(backend: backend)
        _ = client()
    }

    /// Reacquire an idle helper’s socket on the next request. The local SDK verifies the
    /// helper’s signature before sending any text to a process outside this app.
    func client() -> AgentClient {
        guard let server else { return direct }
        do {
            try server.start()
            return direct
        } catch AgentError.busy {
            return AgentClient()
        } catch {
            // Chat on this Mac remains available if the shared socket cannot be created.
            return direct
        }
    }

    func prepare(_ offer: LocalAgentStatus, progress: @escaping @Sendable (Double) -> Void) async throws {
        let current = try await direct.localStatus()
        if current.state == .ready, offer.state == .damaged, let native = backend as? VaporLocalAgent {
            return try await native.prepare(repairing: offer, progress: progress)
        }
        if current.state == .ready { return }
        guard offer == current, current.state == .available || current.state == .damaged else {
            throw current.issue ?? AgentError.setupRequired
        }
        try await direct.prepare(progress: progress)
    }
}
