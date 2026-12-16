// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

enum IOSTabError: Error {
    case unavailable, access, busy, invalid, pairing, storage, presence, camera, interrupted, expired
    case pairingUnconfirmed, openUnconfirmed, returnUnconfirmed

    var recovery: String {
        switch self {
        case .unavailable: "No tab is available. On your Mac, choose iPhone in the handoff window, then Share tab."
        case .access: "Access ended. Check your Vapor subscription and reconnect your Mac."
        case .busy: "Your Mac is busy. Wait a moment before opening the tab."
        case .invalid: "Vapor couldn’t verify the shared tab. Stop sharing on your Mac and share the tab again."
        case .pairing: "Pairing didn’t finish. If your Mac shows this iPhone, forget it there. Then scan a new code."
        case .storage: "Vapor couldn’t use the pairing saved on this device. Check your passcode and try again."
        case .presence: "Vapor couldn’t confirm it’s you. Try again with Face ID, Touch ID, or your passcode."
        case .pairingUnconfirmed: "Vapor couldn’t confirm it’s you. Scan the pairing code again and use Face ID, Touch ID, or your passcode."
        case .openUnconfirmed:
            "Vapor couldn’t confirm it’s you. On your Mac, choose Stop sharing if you see it. "
            + "Choose iPhone, then Share tab. On this iPhone, tap Open shared tab."
        case .camera: "Vapor needs the camera to scan a code. Check Camera access in Settings and try again."
        case .interrupted: "The connection ended. Check the tab on your Mac before opening it again."
        case .expired: "Sharing timed out. Share the tab again on your Mac."
        case .returnUnconfirmed: "Vapor couldn’t confirm the return. Check the tab on your Mac before trying again."
        }
    }
}

/// This route uses the paired device's HTTP authorization. It never falls back to a local browser endpoint.
final class IOSTabRelay: Sendable {
    private let request: URLRequest
    private let hostID: String
    private let session: URLSession

    init(request: URLRequest, hostID: String) throws {
        guard request.url?.absoluteString == "https://vapor.town/api/relay/v2/browser-view",
              request.httpMethod == "POST",
              request.value(forHTTPHeaderField: "Authorization") != nil,
              request.value(forHTTPHeaderField: "Origin") == nil,
              (1...256).contains(hostID.utf8.count),
              !hostID.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw IOSTabError.invalid }
        self.request = request
        self.hostID = hostID
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 5
        config.tlsMinimumSupportedProtocolVersion = .TLSv13
        session = URLSession(configuration: config)
    }

    deinit { session.invalidateAndCancel() }

    func exchange(_ envelope: Data) async throws -> Data {
        guard (1...8192).contains(envelope.count) else { throw IOSTabError.invalid }
        var call = request
        call.timeoutInterval = 5
        call.setValue("application/json", forHTTPHeaderField: "Content-Type")
        call.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        call.httpBody = try encoder.encode(["host_id": hostID, "envelope": envelope.base64EncodedString()])
        return try await Self.exchange(call, in: session)
    }

    static func exchange(_ call: URLRequest, in session: URLSession) async throws -> Data {
        try Task.checkCancellation()
        let task = session.dataTask(with: call)
        let (responses, completion) = AsyncThrowingStream<Data, Error>.makeStream()
        task.delegate = TabResponse(completion)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            task.resume()
            var iterator = responses.makeAsyncIterator()
            guard let value = try await iterator.next() else { throw CancellationError() }
            try Task.checkCancellation()
            return value
        } onCancel: {
            task.cancel()
        }
    }

    static func validate(_ response: URLResponse) throws {
        guard let response = response as? HTTPURLResponse else { throw IOSTabError.invalid }
        switch response.statusCode {
        case 200:
            guard response.mimeType == "application/json",
                  response.value(forHTTPHeaderField: "Cache-Control")?.lowercased().split(separator: ",")
                    .contains(where: { $0.trimmingCharacters(in: .whitespaces) == "no-store" }) == true,
                  response.expectedContentLength <= Int64(maxBody)
            else { throw IOSTabError.invalid }
        case 401, 402, 403: throw IOSTabError.access
        case 404, 409: throw IOSTabError.unavailable
        case 429: throw IOSTabError.busy
        case 503, 504: throw IOSTabError.interrupted
        default: throw IOSTabError.invalid
        }
    }

    // The relay returns one canonical JSON member. Refuse duplicate keys and noncanonical base64.
    static let maxBody = 15 + ((524_288 + 2) / 3) * 4
    static func decode(_ body: Data) throws -> Data {
        let prefix = Data("{\"envelope\":\"".utf8)
        let suffix = Data("\"}".utf8)
        guard body.count <= maxBody, body.starts(with: prefix), body.suffix(suffix.count) == suffix
        else { throw IOSTabError.invalid }
        let encoded = body.dropFirst(prefix.count).dropLast(suffix.count)
        guard let bytes = Data(base64Encoded: encoded), (1...524_288).contains(bytes.count),
              bytes.base64EncodedData() == encoded else { throw IOSTabError.invalid }
        return bytes
    }
}

// One delegate per request. URLSession's serial delegate queue owns the buffer and continuation.
private final class TabResponse: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private var body = Data()
    private var refused: Error?

    init(_ continuation: AsyncThrowingStream<Data, Error>.Continuation) { self.continuation = continuation }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        refused = IOSTabError.invalid
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        do {
            try IOSTabRelay.validate(response)
            completionHandler(.allow)
        } catch {
            refused = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard data.count <= IOSTabRelay.maxBody - body.count else {
            refused = IOSTabError.invalid
            dataTask.cancel()
            return
        }
        body.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        do {
            if let failure = refused ?? error { throw failure }
            guard let response = task.response else { throw IOSTabError.invalid }
            try IOSTabRelay.validate(response)
            continuation.yield(try IOSTabRelay.decode(body))
            continuation.finish()
        } catch {
            continuation.finish(throwing: error)
        }
    }
}
