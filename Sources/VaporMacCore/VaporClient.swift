// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
#if canImport(Security)
import Security
#endif
#if canImport(VaporCoreBindings)
import VaporCoreBindings
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Where a daemon request was sent, so a failure can name what did not answer.
public enum DaemonRoute: Equatable, Hashable, Sendable {
    /// `vapord` on this Mac.
    case localDaemon
    /// A daemon at another address.
    case remoteDaemon
    /// A Mac reached through vapor.town.
    case relay
}

extension RelayConnectionMode {
    public var route: DaemonRoute {
        if isCloudRelay { return .relay }
        return isLocalLoopback ? .localDaemon : .remoteDaemon
    }

    /// Prefix of `connectionKey` for every relay connection.
    public static let relayKeyPrefix = "relay:"
    /// Prefix of `connectionKey` for a direct connection to one daemon.
    public static let localKeyPrefix = "local:"

    /// Names the daemon this mode talks to, to tell one connection's queued prompts from
    /// another's: the local daemon's address, or the relay's host. It holds no token or
    /// other secret, so it can be written to disk.
    public var connectionKey: String {
        switch self {
        case .local(let endpoint):
            switch endpoint.kind {
            case .unixSocket(let path): return "\(Self.localKeyPrefix)unix:\(path)"
            case .tcp(let scheme, let host, let port):
                return "\(Self.localKeyPrefix)\(scheme)://\(host.lowercased())" + (port.map { ":\($0)" } ?? "")
            }
        case .cloudRelay(let baseURL, _):
            return Self.relayKeyPrefix + (baseURL.host?.lowercased() ?? "")
        }
    }
}

/// Typed errors returned by `VaporClient` for local `vapord` and `vapor.town` Cloud Relay requests.
public enum VaporClientError: Error, Equatable, LocalizedError, Sendable {
    case invalidURL
    case invalidResponse
    /// No connection was made: nothing reached the daemon.
    case transportUnavailable(DaemonRoute)
    /// The request was sent and no answer came back in time. The daemon may act on it all the same.
    case requestTimedOut(DaemonRoute)
    case unauthorized
    case subscriptionRequired(upgradeURL: URL?, message: String?)
    case conflict(activeSessions: UInt32)
    case httpError(statusCode: Int, message: String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid Vapor endpoint URL."
        case .transportUnavailable(let route):
            switch route {
            case .localDaemon: return "Could not connect to vapord on this Mac. It may not be running."
            case .remoteDaemon: return "Could not connect to the Vapor daemon at its configured address."
            case .relay: return "Could not connect to vapor.town."
            }
        case .requestTimedOut(let route):
            switch route {
            case .localDaemon: return "vapord on this Mac was reached but did not answer in time."
            case .remoteDaemon: return "The Vapor daemon did not answer in time."
            case .relay: return "The request through vapor.town timed out before an answer came back."
            }
        case .invalidResponse:
            return "Invalid response from server."
        case .unauthorized:
            return "Sign-in expired. Please sign in to vapor.town again."
        case .subscriptionRequired(_, let message):
            return CompanionStorePolicy.subscriptionRequiredDescription(serverMessage: message)
        case .conflict(let activeSessions):
            return "This harness has \(activeSessions) active session\(activeSessions == 1 ? "" : "s")."
        case .httpError(let statusCode, let message):
            return message.isEmpty ? "Server returned HTTP \(statusCode)." : message
        }
    }

    /// The request never got an answer: the daemon was unreachable or too slow. Trying
    /// again later can succeed without changing anything.
    public var isTemporaryTransportFailure: Bool {
        switch self {
        case .transportUnavailable, .requestTimedOut: return true
        default: return false
        }
    }

    /// An interrupted editor may keep edits hidden and ask for fresh evidence.
    /// A denial, a changed record, or an invalid response ends recovery.
    package static func canRetryDraftRead(_ error: any Error) -> Bool {
        canRetryRead(error)
    }

    /// A transport interruption can be retried on the same cursor. An access
    /// denial or malformed response must invalidate the loaded rows.
    public static func canRetryRead(_ error: any Error) -> Bool {
        switch error {
        case let failure as VaporClientError where failure.isTemporaryTransportFailure: true
        case VaporClientError.httpError(let code, _): [408, 429, 502, 503, 504].contains(code)
        case let failure as URLError:
            [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost].contains(failure.code)
        default: false
        }
    }

    /// The Rust transport distinguishes a deadline from a failure to connect.
    /// Once sending starts, a lost or oversized reply leaves the outcome unknown.
    static let nativeTimeoutMessage = "HTTP request timed out"

    /// A gateway between this Mac and the daemon gave up waiting (504), or the request
    /// timed out on the way (408). Like a timeout here, the daemon may have acted on it.
    public var isGatewayTimeout: Bool {
        if case .httpError(let statusCode, _) = self { return statusCode == 504 || statusCode == 408 }
        return false
    }

    /// A stopped connection can lose the reply after the host has accepted a launch.
    public static func transportFailure(nativeMessage: String, route: DaemonRoute) -> VaporClientError {
        switch nativeMessage {
        case "HTTP request failed", "HTTP response interrupted", "HTTP response exceeds byte limit",
             "session stopped", "session ended", "connection task stopped":
            return .invalidResponse
        default:
            return nativeMessage.contains(nativeTimeoutMessage) ? .requestTimedOut(route) : .transportUnavailable(route)
        }
    }

    /// A `URLSession` timeout as the same error case; every other `URLError` is left as it is.
    public static func transportFailure(_ error: URLError, route: DaemonRoute) -> VaporClientError? {
        error.code == .timedOut ? .requestTimedOut(route) : nil
    }
}

/// Platform-neutral HTTP & WebSocket client for local `vapord` and `vapor.town` Cloud Relay.
public struct VaporClient: Sendable {
    public let mode: RelayConnectionMode
    public let cloudBaseURL: URL
    #if os(macOS) || os(iOS)
    private let useNativeTransport: Bool
    #if canImport(VaporCoreBindings)
    private var liveConnection: SurfaceConnection?
    public func connected(to connection: SurfaceConnection?) -> Self {
        var client = self
        if connection?.mode == mode { client.liveConnection = connection }
        return client
    }
    #endif
    private let session: URLSession
    #endif

    #if os(macOS) || os(iOS)
    public init(
        mode: RelayConnectionMode,
        cloudBaseURL: URL = RelayConnectionMode.defaultCloudBaseURL,
        session: URLSession? = nil,
        useNativeTransport: Bool? = nil
    ) {
        self.mode = mode
        self.useNativeTransport = useNativeTransport ?? (session == nil)
        self.cloudBaseURL = cloudBaseURL
        if let session {
            self.session = session
        } else {
            self.session = URLSession(configuration: Self.makeRelaySessionConfiguration())
        }
    }
    #else
    public init(
        mode: RelayConnectionMode,
        cloudBaseURL: URL = RelayConnectionMode.defaultCloudBaseURL
    ) {
        self.mode = mode
        self.cloudBaseURL = cloudBaseURL
    }
    #endif

    /// Builds a `URLSessionConfiguration` for daemon and Cloud Relay requests.
    /// Enforces TLS 1.3 minimum on Apple platforms so system `X25519MLKEM768` hybrid
    /// post-quantum key exchange cannot be downgraded to TLS 1.2 (loopback HTTP is unaffected).
    public static func makeRelaySessionConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        #if canImport(Security)
        config.waitsForConnectivity = false
        config.tlsMinimumSupportedProtocolVersion = .TLSv13
        #endif
        return config
    }

    // MARK: - Pure Request Builders (Linux + macOS + iOS)

    /// Joins `path` (e.g. `"/v1/tasks"`) onto `baseURL` without losing base path prefixes like `"/api/relay"`.
    public static func joinURL(baseURL: URL, path: String, queryItems: [URLQueryItem] = []) -> URL? {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let basePath = components.percentEncodedPath.hasSuffix("/")
            ? String(components.percentEncodedPath.dropLast())
            : components.percentEncodedPath
        let normalizedPath = path.hasPrefix("/") ? path : "/\(path)"
        // Dynamic path segments have already been percent-escaped by encodePathSegment.
        guard let encoded = URLComponents(string: normalizedPath), encoded.host == nil, encoded.query == nil, encoded.fragment == nil else { return nil }
        components.percentEncodedPath = basePath + encoded.percentEncodedPath
        if !queryItems.isEmpty {
            components.queryItems = queryItems
            // Both Axum and URLSearchParams decode a literal plus in a query as a space.
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        return components.url
    }

    public static func encodePathSegment(_ segment: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/")
        return segment.addingPercentEncoding(withAllowedCharacters: allowed) ?? segment
    }

    /// Builds a REST URL targeting either the local `vapord` daemon or `vapor.town` Cloud Relay.
    public func buildURL(path: String, queryItems: [URLQueryItem] = []) -> URL? {
        if case .local(let endpoint) = mode, endpoint.unixSocketPath != nil {
            // The path is carried in a private scheme. Only the Rust Unix transport can send it.
            return Self.joinURL(baseURL: URL(string: "vapor-unix://daemon")!, path: path, queryItems: queryItems)
        }
        guard let baseURL = mode.httpBaseURL else { return nil }
        return Self.joinURL(baseURL: baseURL, path: path, queryItems: queryItems)
    }

    /// Builds a `URLRequest` with automatic `Authorization: Bearer <token>` injection in Cloud Relay mode.
    public func buildRequest(
        method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        body: Data? = nil
    ) throws -> URLRequest {
        guard let url = buildURL(path: path, queryItems: queryItems) else {
            throw VaporClientError.invalidURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token = mode.bearerToken {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    /// Builds the WebSocket upgrade `URLRequest` (`/v1/events` or `/api/relay/v1/events`) with Bearer auth when in Cloud Relay mode.
    public func buildWebSocketRequest() throws -> URLRequest {
        guard let wsURL = mode.wsEventsURL else {
            throw VaporClientError.invalidURL
        }
        var request = URLRequest(url: wsURL)
        if let token = mode.bearerToken {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    /// Builds a `URLRequest` against `vapor.town` Cloud Auth / Billing / Device APIs.
    public func buildCloudRequest(
        method: String,
        path: String,
        bearerToken: String? = nil,
        body: Data? = nil
    ) throws -> URLRequest {
        guard RelayConnectionMode.isSecureCloudURL(cloudBaseURL),
              let url = Self.joinURL(baseURL: cloudBaseURL, path: path) else {
            throw VaporClientError.invalidURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token = bearerToken ?? mode.bearerToken, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    /// Classifies non-2xx HTTP responses, detecting `401`, `402 Payment Required`, and `409 Conflict`.
    public static func classifyHTTPError(statusCode: Int, data: Data) -> VaporClientError {
        let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let nestedError = payload?["error"] as? [String: Any]
        let message = payload?["message"] as? String
            ?? nestedError?["message"] as? String
            ?? payload?["error"] as? String
        if statusCode == 401 {
            return .unauthorized
        }
        if statusCode == 402 {
            let rawURL = payload?["upgrade_url"] as? String ?? payload?["upgradeUrl"] as? String
            let upgradeURL = rawURL.flatMap(URL.init(string:)) ?? RelayConnectionMode.defaultPricingURL
            return .subscriptionRequired(upgradeURL: upgradeURL, message: message)
        }
        if statusCode == 409,
           let conflict = try? JSONDecoder().decode(DeleteAccountConflict.self, from: data) {
            return .conflict(activeSessions: conflict.activeSessions)
        }
        let rawMsg = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return .httpError(statusCode: statusCode, message: message ?? rawMsg)
    }

    public func buildStartDeviceAuthRequest(deviceName: String, kind: String, hostId: String? = nil) throws -> URLRequest {
        struct Body: Encodable { let deviceName: String; let kind: String; let hostId: String? }
        return try buildCloudRequest(
            method: "POST", path: "/api/device/start", bearerToken: "",
            body: JSONEncoder().encode(Body(deviceName: deviceName, kind: kind, hostId: hostId))
        )
    }

    public func buildPollDeviceAuthRequest(deviceCode: String) throws -> URLRequest {
        struct Body: Encodable { let deviceCode: String }
        return try buildCloudRequest(
            method: "POST", path: "/api/device/poll", bearerToken: "",
            body: JSONEncoder().encode(Body(deviceCode: deviceCode))
        )
    }

    private func hostQuery(_ hostId: String?) -> [URLQueryItem] {
        hostId.map { [URLQueryItem(name: "host_id", value: $0)] } ?? []
    }

    /// `POST /v1/accounts/{id}/claim-reset`. A person's request carries `by=person` and names
    /// no session; an unattended one carries neither, so the daemon redeems at most one earned
    /// reset per limit window for it. Daemons that predate the mark ignore the query.
    public func buildClaimResetRequest(accountId: String, hostId: String? = nil,
                                       requester: ClaimResetRequester) throws -> URLRequest {
        let path = "/v1/accounts/\(Self.encodePathSegment(accountId))/claim-reset"
        let mark = requester == .person ? [URLQueryItem(name: "by", value: "person")] : []
        return try buildRequest(method: "POST", path: path, queryItems: hostQuery(hostId) + mark)
    }

    // MARK: - Pure Request Builders for ML, Forum, Blobs & D1/R2 Sync (Linux + macOS + iOS)

    public func buildMLTranscribeRequest(_ payload: MLTranscribeRequest) throws -> URLRequest {
        try buildMLRequest("transcribe", payload)
    }

    public func buildMLEmbedRequest(_ payload: MLEmbedRequest) throws -> URLRequest {
        try buildMLRequest("embed", payload)
    }

    public func buildMLDecideRequest(_ payload: MLDecideRequest) throws -> URLRequest {
        try buildMLRequest("decide", payload)
    }

    public func buildMLCompleteRequest(_ payload: MLCompleteRequest) throws -> URLRequest {
        try buildMLRequest("complete", payload)
    }

    public func buildMLIconRequest(_ payload: MLIconRequest) throws -> URLRequest {
        try buildMLRequest("icon", payload)
    }

    private func buildMLRequest<T: Encodable>(_ operation: String, _ payload: T) throws -> URLRequest {
        var request = try buildRequest(method: "POST", path: "/v1/ml/" + operation, body: JSONEncoder().encode(payload))
        // The first Clef request also compiles its Core ML packages on this device.
        request.timeoutInterval = operation == "decide" || operation == "complete" ? 180 : 60
        return request
    }

    public func buildWorkspacePageRequest(_ page: InstalledWorkspacePage, hostId: String? = nil) throws -> URLRequest {
        _ = try InstalledWorkspacePage.checked([page])
        guard !mode.isCloudRelay || hostId?.isEmpty == false else { throw VaporClientError.invalidURL }
        return try buildRequest(method: "GET", path: "/v1/ui/pages/" + page.id,
            queryItems: hostQuery(hostId) + [URLQueryItem(name: "plugin_id", value: page.pluginId)])
    }

    public func buildSessionHistoryRequest(hostId: String?, query: String, before: SessionHistoryCursor?) throws -> URLRequest {
        guard !mode.isCloudRelay || hostId?.isEmpty == false, query.utf8.count <= 256, before?.isValid != false else {
            throw VaporClientError.invalidURL
        }
        var items = hostQuery(hostId) + [URLQueryItem(name: "limit", value: "25")]
        if !query.isEmpty { items.append(URLQueryItem(name: "q", value: query)) }
        if let before {
            items.append(URLQueryItem(name: "before_updated_at", value: before.updatedAtSecs))
            items.append(URLQueryItem(name: "before_id", value: before.id))
        }
        return try buildRequest(method: "GET", path: "/v1/history/tasks", queryItems: items)
    }

    public func buildForumSnapshotRequest(project: String? = nil, hostId: String? = nil) throws -> URLRequest {
        var query = hostQuery(hostId)
        if let project, !project.isEmpty {
            query.append(URLQueryItem(name: "project", value: project))
        }
        return try buildRequest(method: "GET", path: "/v1/forum/snapshot", queryItems: query)
    }

    public func buildForumThreadsRequest(project: String? = nil, hostId: String? = nil) throws -> URLRequest {
        var query = hostQuery(hostId)
        if let project, !project.isEmpty {
            query.append(URLQueryItem(name: "project", value: project))
        }
        return try buildRequest(method: "GET", path: "/v1/forum/threads", queryItems: query)
    }

    public func buildForumPostCreateRequest(_ payload: ForumPostRequest, hostId: String? = nil,
                                            project: String? = nil) throws -> URLRequest {
        try buildRequest(
            method: "POST",
            path: "/v1/forum/posts",
            queryItems: hostQuery(hostId) + (project.map { [URLQueryItem(name: "project", value: $0)] } ?? []),
            body: JSONEncoder().encode(payload)
        )
    }

    public func buildForumAnswerQuestionRequest(
        questionId: String,
        payload: ForumAnswerRequest,
        hostId: String? = nil,
        project: String? = nil
    ) throws -> URLRequest {
        let encoded = Self.encodePathSegment(questionId)
        return try buildRequest(
            method: "POST",
            path: "/v1/forum/questions/\(encoded)/answer",
            queryItems: hostQuery(hostId) + (project.map { [URLQueryItem(name: "project", value: $0)] } ?? []),
            body: JSONEncoder().encode(payload)
        )
    }

    public func buildBlobFetchRequest(sha256: String, hostId: String? = nil) throws -> URLRequest {
        let clean = sha256.hasPrefix("sha256:") ? String(sha256.dropFirst("sha256:".count)) : sha256
        let encoded = Self.encodePathSegment(clean)
        var request = try buildRequest(method: "GET", path: "/v1/blobs/\(encoded)", queryItems: hostQuery(hostId))
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        return request
    }

    public func buildBlobUploadRequest(sha256: String, data: Data, mimeType: String = "image/png") throws -> URLRequest {
        let clean = sha256.hasPrefix("sha256:") ? String(sha256.dropFirst("sha256:".count)) : sha256
        let encoded = Self.encodePathSegment(clean)
        guard let url = buildURL(path: "/v1/blobs/\(encoded)") else {
            throw VaporClientError.invalidURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.httpBody = data
        request.setValue(mimeType, forHTTPHeaderField: "Content-Type")
        if let token = mode.bearerToken {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    public func buildSyncPushRequest(_ payload: SyncPushRequest, token: String? = nil) throws -> URLRequest {
        try buildCloudRequest(
            method: "POST",
            path: "/api/relay/v1/sync/push",
            bearerToken: token,
            body: JSONEncoder().encode(payload)
        )
    }

    public func buildSyncPullRequest(_ payload: SyncPullRequest, token: String? = nil) throws -> URLRequest {
        try buildCloudRequest(
            method: "POST",
            path: "/api/relay/v1/sync/pull",
            bearerToken: token,
            body: JSONEncoder().encode(payload)
        )
    }

    public func buildSyncQuotaRequest(token: String? = nil) throws -> URLRequest {
        try buildCloudRequest(method: "GET", path: "/api/relay/v1/sync/quota", bearerToken: token)
    }

    /// The daemon gives Rex six seconds to answer, after any request already in Rex has
    /// had its six. A person who clicked is not kept a minute for an answer that would
    /// say only that Rex is slow.
    static let focusTimeout: TimeInterval = 15

    // MARK: - Async Network Operations (macOS + iOS)

    #if os(macOS) || os(iOS)
    public func fetchHealth() async throws -> HealthResponse {
        try await sendDecoded(method: "GET", path: "/v1/health")
    }

    /// `GET /v2/meta` (C6). Nil from a daemon too old to serve it.
    public func fetchFeatures(hostId: String? = nil) async throws -> DaemonFeatures? {
        do {
            let features: DaemonFeatures = try await sendDecoded(method: "GET", path: "/v2/meta", queryItems: hostQuery(hostId))
            return features
        } catch VaporClientError.httpError(let statusCode, _) where statusCode == 404 || statusCode == 405 {
            return nil
        }
    }

    /// Negotiate before sending a prompt. A failed read is always safe to retry manually.
    public func routeForDispatch(_ selection: SessionModelPreference, hostId: String?) async throws -> SessionModelPreference? {
        try await prepareDispatch(selection, hostId: hostId).route
    }

    /// Use the same metadata response for the model and the identity of the local launch host.
    public func prepareDispatch(_ selection: SessionModelPreference, hostId: String?) async throws
        -> (route: SessionModelPreference?, receiptHost: String?) {
        if mode.isCloudRelay, hostId == nil {
            // “All Macs” lets the relay place a normal automatic session. An explicit
            // request needs one identity for both capability discovery and the write.
            if let requirement = selection.relayHostRequirement {
                throw VaporClientError.httpError(statusCode: 422, message: requirement)
            }
            return (nil, nil)
        }
        let features = try await dispatchFeatures(hostId: hostId)
        let route = try selection.dispatchRoute(features: features)
        guard case .local(let endpoint) = mode, endpoint == .defaultLocal,
              features?.features.contains("local-dispatch-receipts-v1") == true else { return (route, nil) }
        guard route != nil else { throw VaporClientError.invalidResponse }
        return (route, try receiptHost(features, expected: hostId))
    }

    /// A launch from the harness list requires its own advertised capability.
    // spec[impl naming.compat.no-feature-list]
    public func providerReceiptHost(hostId: String?) async throws -> String? {
        guard mode == .local(.defaultLocal) else { return nil }
        let features = try await dispatchFeatures(hostId: hostId)
        guard features?.features.contains("local-dispatch-provider-receipts-v1") == true else { return nil }
        return try receiptHost(features, expected: hostId)
    }

    // Even a host that lacks receipts must match before it can receive a prompt.
    private func dispatchFeatures(hostId: String?) async throws -> DaemonFeatures? {
        let features = try await fetchFeatures(hostId: hostId)
        if let hostId, let reported = features?.host, !SessionIdentity.same(hostId, reported) {
            throw VaporClientError.invalidResponse
        }
        return features
    }

    private func receiptHost(_ features: DaemonFeatures?, expected hostId: String?) throws -> String {
        guard let host = features?.host,
              !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              hostId.map({ SessionIdentity.same($0, host) }) ?? true else {
            throw VaporClientError.invalidResponse
        }
        return host
    }

    public func fetchHosts() async throws -> [HostSummary] {
        try await sendDecoded(method: "GET", path: "/v1/hosts")
    }

    public func fetchSnapshot() async throws -> PoolSnapshot {
        try await sendDecoded(method: "GET", path: "/v1/snapshot")
    }

    public func fetchLocalTrailRunways() async throws -> TrailRunways {
        guard mode.isLocalLoopback else { return TrailRunways() }
        return try await sendDecoded(method: "GET", path: "/v1/snapshot")
    }

    public func fetchTasks() async throws -> [TaskRecord] {
        try await sendDecoded(method: "GET", path: "/v1/tasks")
    }

    public func fetchSessionHistory(hostId: String?, query: String, before: SessionHistoryCursor?) async throws -> SessionHistoryPage {
        let request = try buildSessionHistoryRequest(hostId: hostId, query: query, before: before)
        let data = try await executeRaw(request, responseLimit: 512 * 1024)
        let page = try JSONDecoder().decode(SessionHistoryPage.self, from: data)
        let ids = Set(page.tasks.map(\.identityKey))
        guard page.tasks.count <= 25, ids.count == page.tasks.count,
              Set(page.previewIds.map(SessionIdentity.component)).isSubset(of: ids),
              page.nextCursor?.isValid != false else { throw VaporClientError.invalidResponse }
        if let next = page.nextCursor, let before, !next.precedes(before) { throw VaporClientError.invalidResponse }
        return page
    }

    public func fetchProjects() async throws -> [ProjectInfo] {
        try await sendDecoded(method: "GET", path: "/v1/projects")
    }

    // spec[impl library.capture.prompt-links+2]
    // Only an explicit Send from the composer can identify the person's
    // writing. Automatic placement has no single host scope for Links.
    public func dispatchTask(_ request: DispatchRequest, personPrompt: Bool = false) async throws -> DispatchResponse {
        guard request.capture == nil || request.route != nil else { throw VaporClientError.invalidURL }
        let authored = personPrompt && request.capture == nil && request.hostId?.isEmpty == false
        let reply: DispatchResponse
        do {
            if request.route != nil {
                guard mode.isCloudRelay, request.provider == nil, let host = request.hostId, !host.isEmpty else {
                    throw VaporClientError.invalidURL
                }
                var launch = try buildRequest(method: "POST", path: "/v2/dispatch", queryItems: hostQuery(host),
                                              body: JSONEncoder().encode(request))
                // Older relays accept only host_id in the v2 query.
                if authored { launch.setValue("person", forHTTPHeaderField: "X-Vapor-Prompt-Author") }
                reply = try await executeDecoded(launch)
            } else {
                let query = authored ? [URLQueryItem(name: "prompt_author", value: "person")] : []
                reply = try await sendDecoded(method: "POST", path: "/v1/dispatch", queryItems: query,
                                              body: JSONEncoder().encode(request))
            }
        } catch is DecodingError {
            throw VaporClientError.invalidResponse
        }
        guard reply.confirmsLaunch(on: request.hostId, allowMissingHost: request.route == nil) else {
            throw VaporClientError.invalidResponse
        }
        return reply
    }

    /// Shows a session in Rex. The daemon answers 409 when a later request for another
    /// session took this one's place.
    public func focusTask(id: String, hostId: String? = nil) async throws -> FocusTaskResponse {
        let encoded = Self.encodePathSegment(id)
        var request = try buildRequest(method: "POST", path: "/v1/tasks/\(encoded)/focus", queryItems: hostQuery(hostId))
        request.timeoutInterval = Self.focusTimeout
        return try JSONDecoder().decode(FocusTaskResponse.self, from: try await executeRaw(request))
    }

    public func dismissTask(id: String, hostId: String? = nil) async throws -> DismissTaskResponse {
        let encoded = Self.encodePathSegment(id)
        return try await sendDecoded(method: "DELETE", path: "/v1/tasks/\(encoded)", queryItems: hostQuery(hostId))
    }

    /// The selected record binds a control to its host, wrapper, and original Rex pane.
    /// Older daemons lack this route; they cannot confirm an archive.
    public func archiveSession(_ task: TaskRecord, action: SessionArchiveAction, confirmedHost host: String) async throws -> SessionArchiveOutcome {
        guard !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              task.hostId.map({ SessionIdentity.same($0, host) }) ?? !mode.isCloudRelay else {
            throw VaporClientError.invalidURL
        }
        let target = SessionArchiveRequest(task, action: action, host: host)
        let reply: SessionArchiveReply = try await sendDecoded(method: "POST",
            path: "/v1/tasks/\(Self.encodePathSegment(task.id))/archive",
            queryItems: hostQuery(host), body: try JSONEncoder().encode(target))
        return reply.outcome
    }

    /// Closes a session's pane in Rex and lists it as closed. Refused (409) while it works.
    /// An older daemon without this route answers 404.
    /// `updatedAt` is when the session last changed as shown; the daemon refuses (409) to
    /// close one that changed since, such as one that started working again.
    public func closeTask(id: String, updatedAt: UInt64? = nil, hostId: String? = nil) async throws -> TaskRecord {
        let encoded = Self.encodePathSegment(id)
        let seen = updatedAt.map { [URLQueryItem(name: "updated_at", value: String($0))] } ?? []
        return try await sendDecoded(method: "POST", path: "/v1/tasks/\(encoded)/close", queryItems: hostQuery(hostId) + seen)
    }

    /// Interrupts a working session (Escape in its Rex pane); it stays open.
    public func stopTask(id: String, hostId: String? = nil) async throws -> TaskRecord {
        let encoded = Self.encodePathSegment(id)
        return try await sendDecoded(method: "POST", path: "/v1/tasks/\(encoded)/stop", queryItems: hostQuery(hostId))
    }

    public func fetchPlugins() async throws -> [PluginInfo] {
        try await sendDecoded(method: "GET", path: "/v1/plugins")
    }

    /// Asks the daemon to read its extensions folder again. Needs a daemon at 0.5 or newer.
    public func reloadPlugins() async throws -> [PluginInfo] {
        try await sendDecoded(method: "POST", path: "/v1/plugins/reload")
    }

    public func probeNow(hostId: String? = nil) async throws {
        _ = try await probeSnapshot(hostId: hostId, timeoutInterval: 15)
    }

    /// Some daemons return their refreshed pool directly; others publish it on the event stream.
    public func probeSnapshot(hostId: String? = nil, timeoutInterval: TimeInterval = 45) async throws -> PoolSnapshot? {
        var request = try buildRequest(method: "POST", path: "/v1/probe", queryItems: hostQuery(hostId))
        request.timeoutInterval = timeoutInterval
        let data = try await executeRaw(request)
        return try? JSONDecoder().decode(PoolSnapshot.self, from: data)
    }

    public func claimReset(accountId: String, hostId: String? = nil,
                           requester: ClaimResetRequester) async throws -> ClaimResetResponse {
        let request = try buildClaimResetRequest(accountId: accountId, hostId: hostId, requester: requester)
        return try JSONDecoder().decode(ClaimResetResponse.self, from: await executeRaw(request))
    }

    public func importLocalAccounts() async throws -> ImportAccountsResponse {
        var request = try buildRequest(method: "POST", path: "/v1/accounts/import")
        request.timeoutInterval = 60
        let data = try await executeRaw(request)
        return try JSONDecoder().decode(ImportAccountsResponse.self, from: data)
    }

    public func qualifyLocalAccount(id: String) async throws -> ImportAccountsResponse {
        guard mode.isLocalLoopback else { throw VaporClientError.invalidURL }
        let path = "/v1/accounts/\(Self.encodePathSegment(id))/qualify"
        var request = try buildRequest(method: "POST", path: path, body: Data("{}".utf8))
        request.timeoutInterval = 110
        let data = try await executeRaw(request)
        return try JSONDecoder().decode(ImportAccountsResponse.self, from: data)
    }

    public func holdAccount(id: String, reason: String? = nil, hostId: String? = nil) async throws {
        let encoded = Self.encodePathSegment(id)
        let body = try JSONEncoder().encode(HoldAccountRequest(reason: reason))
        _ = try await sendRaw(method: "POST", path: "/v1/accounts/\(encoded)/hold", queryItems: hostQuery(hostId), body: body)
    }

    public func unholdAccount(id: String, hostId: String? = nil) async throws {
        let encoded = Self.encodePathSegment(id)
        _ = try await sendRaw(method: "POST", path: "/v1/accounts/\(encoded)/unhold", queryItems: hostQuery(hostId))
    }

    public func removeAccount(id: String, force: Bool = false, hostId: String? = nil) async throws -> DeleteAccountResponse {
        let encoded = Self.encodePathSegment(id)
        let query = hostQuery(hostId) + (force ? [URLQueryItem(name: "force", value: "true")] : [])
        return try await sendDecoded(method: "DELETE", path: "/v1/accounts/\(encoded)", queryItems: query)
    }

    public func addAccount(_ record: AccountRecord) async throws {
        let body = try JSONEncoder().encode(record)
        _ = try await sendRaw(method: "POST", path: "/v1/accounts", body: body)
    }

    /// The host allocates the final ID and browser profile under its enrollment lock.
    public func createHarness(_ record: AccountRecord) async throws -> AccountRecord {
        guard mode.isLocalLoopback else { throw VaporClientError.invalidURL }
        return try await sendDecoded(method: "POST", path: "/v1/accounts/new", body: JSONEncoder().encode(record))
    }

    public func activateAccount(id: String) async throws -> SwitchSlotResponse {
        guard mode.isLocalLoopback else { throw VaporClientError.invalidURL }
        let encoded = Self.encodePathSegment(id)
        var request = try buildRequest(method: "POST", path: "/v1/accounts/\(encoded)/activate", body: Data("{}".utf8))
        request.timeoutInterval = 120
        return try JSONDecoder().decode(SwitchSlotResponse.self, from: await executeRaw(request))
    }

    public func renewAccountSignIn(id: String) async throws -> RenewSignInResponse {
        guard mode.isLocalLoopback else { throw VaporClientError.invalidURL }
        let encoded = Self.encodePathSegment(id)
        var request = try buildRequest(method: "POST", path: "/v1/accounts/\(encoded)/renew-sign-in", body: Data("{}".utf8))
        request.timeoutInterval = 120
        return try JSONDecoder().decode(RenewSignInResponse.self, from: await executeRaw(request))
    }

    // MARK: - vapor.town Cloud Auth, Billing & APNs Push Registration

    public func startDeviceAuth(deviceName: String, kind: String, hostId: String? = nil) async throws -> DeviceAuthStartResponse {
        let request = try buildStartDeviceAuthRequest(deviceName: deviceName, kind: kind, hostId: hostId)
        return try await executeDecoded(request)
    }

    public func pollDeviceAuth(deviceCode: String) async throws -> DeviceAuthPollResponse {
        let request = try buildPollDeviceAuthRequest(deviceCode: deviceCode)
        return try await executeDecoded(request)
    }

    /// The vapor.town account id for this device's sign-in (`GET /api/device/current`).
    public func fetchCurrentDeviceUserId(token: String) async throws -> String? {
        struct Current: Decodable { struct User: Decodable { let id: String? }; let user: User? }
        let request = try buildCloudRequest(method: "GET", path: "/api/device/current", bearerToken: token)
        let current: Current = try await executeDecoded(request)
        return current.user?.id
    }

    public func revokeCurrentDevice(token: String) async throws {
        let request = try buildCloudRequest(method: "DELETE", path: "/api/device/current", bearerToken: token)
        _ = try await executeRaw(request)
    }

    /// The email of the vapor.town account this device token belongs to, from `GET /api/device/current`.
    /// `/api/billing/status` does not name the account; this does.
    public func fetchCurrentDeviceEmail(token: String) async throws -> String? {
        struct Current: Decodable { struct User: Decodable { let email: String? }; let user: User? }
        let request = try buildCloudRequest(method: "GET", path: "/api/device/current", bearerToken: token)
        let current: Current = try await executeDecoded(request)
        guard let email = current.user?.email, !email.isEmpty else { return nil }
        return email
    }

    public func fetchBillingStatus(token: String? = nil) async throws -> CloudBillingStatus {
        let request = try buildCloudRequest(
            method: "GET",
            path: "/api/billing/status",
            bearerToken: token
        )
        return try await executeDecoded(request)
    }

    public func registerPushToken(
        apnsToken: String,
        environment: String,
        token: String? = nil
    ) async throws -> RegisteredDevice {
        let payload = PushTokenRegistrationRequest(
            apnsToken: apnsToken,
            environment: environment
        )
        let body = try JSONEncoder().encode(payload)
        let request = try buildCloudRequest(
            method: "POST",
            path: "/api/devices/push-token",
            bearerToken: token,
            body: body
        )
        return try await executeDecoded(request)
    }

    // MARK: - Local ML, Forum, Content-Addressed Blobs & Per-User D1 Sync

    public func mlTranscribe(_ payload: MLTranscribeRequest) async throws -> MLTranscribeResponse {
        try await executeDecoded(buildMLTranscribeRequest(payload))
    }

    public func mlEmbed(_ payload: MLEmbedRequest) async throws -> MLEmbedResponse {
        try await executeDecoded(buildMLEmbedRequest(payload))
    }

    public func mlDecide(_ payload: MLDecideRequest) async throws -> MLDecideResponse {
        try await executeDecoded(buildMLDecideRequest(payload))
    }

    public func mlComplete(_ payload: MLCompleteRequest) async throws -> MLCompleteResponse {
        try await executeDecoded(buildMLCompleteRequest(payload))
    }

    public func mlGenerateIcon(_ payload: MLIconRequest) async throws -> MLIconResponse {
        try await executeDecoded(buildMLIconRequest(payload))
    }

    public func installedWorkspacePages(hostId: String? = nil) async throws -> [InstalledWorkspacePage] {
        if mode.isCloudRelay && hostId?.isEmpty != false { throw VaporClientError.invalidURL }
        let response: [InstalledWorkspacePage] = try await executeDecoded(buildRequest(method: "GET", path: "/v1/ui/pages", queryItems: hostQuery(hostId)))
        return try InstalledWorkspacePage.checked(response)
    }

    public func workspacePage(_ page: InstalledWorkspacePage, hostId: String? = nil) async throws -> VaporViewNode {
        let wire: JSONValue = try await executeDecoded(buildWorkspacePageRequest(page, hostId: hostId))
        guard let node = VaporAppCoreBridge.nativeSlot(wire, task: nil) else { throw WorkspacePageError.invalid }
        return node
    }

    public func sessionSlots(ids: [String], slots: [VaporSlotId], hostId: String?) async throws -> [String: [String: JSONValue]] {
        if mode.isCloudRelay && hostId?.isEmpty != false { throw VaporClientError.invalidURL }
        let data = try JSONEncoder().encode(["ids": ids, "slots": slots.map(\.rawValue)])
        return try await executeDecoded(buildRequest(method: "POST", path: "/v1/ui/session-slots", queryItems: hostQuery(hostId), body: data))
    }

    public func registry(hostId: String?) async throws -> [RegistryPackage] {
        let index: RegistryIndex = try await executeDecoded(buildRequest(method: "GET", path: "/v1/registry", queryItems: hostQuery(hostId)))
        guard index.schema == 1 else { throw RegistryError.version }
        return index.packages
    }

    public func registryBlob(_ package: RegistryPackage, hostId: String?) async throws -> Data {
        struct Blob: Decodable { let sha256: String; let bytes: Int64; let publisher: String; let encoding: String; let data: String }
        try package.validate()
        if mode.isCloudRelay && hostId == nil { throw RegistryError.mismatchedPackage }
        let response: Blob = try await executeDecoded(buildRequest(method: "GET",
            path: "/v1/registry/blobs/" + package.sha256 + ".vpkg", queryItems: hostQuery(hostId)))
        guard response.sha256 == package.sha256, response.bytes == package.bytes, response.publisher == package.publisher,
              response.encoding == "base64", response.data.utf8.count <= 699_052,
              let bytes = Data(base64Encoded: response.data), bytes.count == package.bytes else { throw RegistryError.mismatchedPackage }
        return bytes
    }

    public func previewPackage(_ package: RegistryPackage, hostId: String?) async throws -> RegistryPreview {
        let payload = ["id": package.id, "version": package.version, "sha256": package.sha256]
        let preview: RegistryPreview = try await executeDecoded(buildRequest(method: "POST", path: "/v1/registry/preview",
            queryItems: hostQuery(hostId), body: JSONEncoder().encode(payload)))
        guard package.matches(preview) else { throw RegistryError.mismatchedPackage }
        _ = try preview.grants()
        return preview
    }

    public func installApprovedPackage(_ preview: RegistryPreview, hostId: String?) async throws {
        _ = try preview.grants()
        let payload: [String: JSONValue] = ["id": .string(preview.id), "version": .string(preview.version),
            "sha256": .string(preview.sha256), "approval_token": .string(preview.approvalToken), "approve_permissions": true]
        let result: RegistryPreview = try await executeDecoded(buildRequest(method: "POST", path: "/v1/registry/install",
            queryItems: hostQuery(hostId), body: JSONEncoder().encode(payload)))
        guard result.sha256 == preview.sha256, result.publisher == preview.publisher, result.id == preview.id,
              result.version == preview.version else { throw RegistryError.mismatchedPackage }
    }

    public func fetchForumSnapshot(project: String? = nil, hostId: String? = nil) async throws -> ForumSnapshot {
        try await executeDecoded(buildForumSnapshotRequest(project: project, hostId: hostId))
    }

    public func fetchForumThreads(project: String? = nil, hostId: String? = nil) async throws -> [ForumThread] {
        try await executeDecoded(buildForumThreadsRequest(project: project, hostId: hostId))
    }

    public func fetchPairedForumPostLocation(id: String, project: String, hostId: String) async throws -> ForumPostLocation {
        guard mode.isCloudRelay, ForumPostReference.accepts(id), !project.isEmpty, !hostId.isEmpty else {
            throw VaporClientError.invalidURL
        }
        let request = try buildRequest(method: "GET", path: "/v1/forum/posts/\(id)",
                                       queryItems: hostQuery(hostId) + [URLQueryItem(name: "project", value: project)])
        return try JSONDecoder().decode(ForumPostLocation.self, from: await executeRaw(request, responseLimit: 4 * 1024 * 1024))
    }

    public func dispatchPairedForumPost(id: String, confirmed: ForumPostDispatchRequest) async throws -> DispatchResponse {
        guard mode.isCloudRelay, ForumPostReference.accepts(id), !confirmed.hostId.isEmpty else { throw VaporClientError.invalidURL }
        return try await sendDecoded(method: "POST", path: "/v1/forum/posts/\(id)/dispatch", queryItems: hostQuery(confirmed.hostId),
                                     body: JSONEncoder().encode(confirmed))
    }

    public func createForumPost(_ payload: ForumPostRequest, hostId: String? = nil,
                                project: String? = nil) async throws -> ForumPost {
        try await executeDecoded(buildForumPostCreateRequest(payload, hostId: hostId, project: project))
    }

    public func answerForumQuestion(
        questionId: String,
        payload: ForumAnswerRequest,
        hostId: String? = nil,
        project: String? = nil
    ) async throws -> ForumQuestion {
        try await executeDecoded(
            buildForumAnswerQuestionRequest(questionId: questionId, payload: payload, hostId: hostId, project: project)
        )
    }

    public func fetchBlob(sha256: String, hostId: String? = nil) async throws -> Data {
        try await executeRaw(buildBlobFetchRequest(sha256: sha256, hostId: hostId))
    }

    public func uploadBlob(sha256: String, data: Data, mimeType: String = "image/png") async throws {
        _ = try await executeRaw(buildBlobUploadRequest(sha256: sha256, data: data, mimeType: mimeType))
    }

    public func syncPush(_ payload: SyncPushRequest, token: String? = nil) async throws -> SyncPushResponse {
        try await executeDecoded(buildSyncPushRequest(payload, token: token))
    }

    public func syncPull(_ payload: SyncPullRequest, token: String? = nil) async throws -> SyncPullResponse {
        try await executeDecoded(buildSyncPullRequest(payload, token: token))
    }

    public func fetchSyncQuota(token: String? = nil) async throws -> SyncQuotaStatus {
        try await executeDecoded(buildSyncQuotaRequest(token: token))
    }

    // MARK: - Private Execution Helpers

    private func sendRaw(
        method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        body: Data? = nil
    ) async throws -> Data {
        let request = try buildRequest(method: method, path: path, queryItems: queryItems, body: body)
        return try await executeRaw(request)
    }

    private func sendDecoded<T: Decodable>(
        method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        body: Data? = nil
    ) async throws -> T {
        let data = try await sendRaw(method: method, path: path, queryItems: queryItems, body: body)
        return try JSONDecoder().decode(T.self, from: data)
    }

    func executeRaw(_ request: URLRequest, responseLimit: Int? = nil) async throws -> Data {
        #if canImport(VaporCoreBindings)
        if useNativeTransport, let path = nativePath(for: request) {
            let options = SurfaceRequestOptions(responseLimit: UInt32(responseLimit ?? 24 * 1024 * 1024),
                timeoutMs: UInt32(min(180, max(1, request.timeoutInterval)) * 1000),
                contentType: request.value(forHTTPHeaderField: "Content-Type"))
            let method = request.httpMethod ?? "GET", body = request.httpBody ?? Data()
            let result: SurfaceHttpReply
            do {
                if let liveConnection {
                    result = try await liveConnection.session.requestWithOptions(method: method, path: path, body: body, options: options)
                } else {
                    result = try await surfaceRequestWithOptions(endpoint: mode.surfaceEndpoint(), relay: mode.isCloudRelay,
                        bearer: mode.bearerToken, method: method, path: path, body: body, options: options)
                }
            } catch SurfaceError.Unavailable(let message) {
                throw VaporClientError.transportFailure(nativeMessage: message, route: mode.route)
            } catch SurfaceError.Invalid(let message)
                where VaporClientError.transportFailure(nativeMessage: message, route: mode.route) == .invalidResponse {
                throw VaporClientError.invalidResponse
            }
            guard (200..<300).contains(result.status) else {
                throw Self.classifyHTTPError(statusCode: Int(result.status), data: result.body)
            }
            return result.body
        }
        #endif
        guard request.url?.scheme != "vapor-unix" else { throw VaporClientError.invalidURL }
        do {
            return try await executeWithSession(request, responseLimit: responseLimit)
        } catch let error as URLError {
            throw VaporClientError.transportFailure(error, route: mode.route) ?? error
        }
    }

    private func executeWithSession(_ request: URLRequest, responseLimit: Int?) async throws -> Data {
        guard let responseLimit else {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw VaporClientError.invalidResponse }
            guard (200..<300).contains(http.statusCode) else { throw Self.classifyHTTPError(statusCode: http.statusCode, data: data) }
            return data
        }
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse else { throw VaporClientError.invalidResponse }
        let success = (200...299).contains(http.statusCode)
        let cap = success ? responseLimit : 4096
        if success && response.expectedContentLength > cap { throw VaporClientError.invalidResponse }
        var data = Data()
        for try await byte in bytes {
            if data.count == cap {
                if success { throw VaporClientError.invalidResponse }
                break
            }
            data.append(byte)
        }
        guard success else { throw Self.classifyHTTPError(statusCode: http.statusCode, data: data) }
        return data
    }

    /// Only a daemon request built against this mode may acquire its bearer or Unix socket.
    /// Cloud account, billing, and replica identity requests retain their own explicit credentials.
    func nativePath(for request: URLRequest) -> String? {
        guard let url = request.url, let target = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let baseURL = buildURL(path: "/"), let base = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              target.scheme == base.scheme, target.host == base.host, target.port == base.port,
              target.user == nil, target.password == nil, target.fragment == nil,
              request.value(forHTTPHeaderField: "Authorization") == mode.bearerToken.map({ "Bearer " + $0 }),
              target.percentEncodedPath.hasPrefix(base.percentEncodedPath) else { return nil }
        let path = "/" + target.percentEncodedPath.dropFirst(base.percentEncodedPath.count)
        guard path.hasPrefix("/v1/"), !path.hasPrefix("/v1/sync/") else { return nil }
        return path + (target.percentEncodedQuery.map { "?" + $0 } ?? "")
    }

    private func executeDecoded<T: Decodable>(_ request: URLRequest) async throws -> T {
        let data = try await executeRaw(request)
        return try JSONDecoder().decode(T.self, from: data)
    }
    #endif
}
