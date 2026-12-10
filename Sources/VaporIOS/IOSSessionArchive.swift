// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporMacCore

struct IOSArchiveScope: Equatable {
    let mode: RelayConnectionMode
    let readable: Bool
}

extension IOSPoolStore: CompanionArchiveSurface {
    var canReadArchive: Bool {
        #if DEBUG && targetEnvironment(simulator)
        if isPreview { return IOSPreviewScenario.current == .sessionArchive }
        #endif
        return isSignedIn && !isPreview && !state.subscriptionRequired
    }
    var canControlArchive: Bool { canReadArchive && selectedTab == .tasks }
}

#if DEBUG && targetEnvironment(simulator)
/// The archive interaction journey intercepts every request, including unexpected ones.
final class IOSArchiveJourneyReply: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url,
              URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(URLQueryItem(name: "host_id", value: "studio")) == true else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return
        }
        let json: [String: Any]
        if request.httpMethod == "GET", url.path.hasSuffix("/v2/meta") {
            json = ["host":"studio", "features":[["name":"confirmed-session-archive"]]]
        } else if request.httpMethod == "POST", url.path.hasSuffix("/v1/tasks/studio-review/archive") { json = ["outcome":"closed"] }
        else if request.httpMethod == "POST", url.path.hasSuffix("/v1/tasks/studio-build/archive") { json = ["outcome":"stop_requested"] }
        else { client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL)); return }
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil),
              let data = try? JSONSerialization.data(withJSONObject: json) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
#endif
