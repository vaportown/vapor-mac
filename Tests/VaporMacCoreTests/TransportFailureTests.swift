// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import VaporMacCore

/// A request that timed out reached the daemon; a connection that was never made did not.
/// The two read differently and are handled differently.
final class TransportFailureTests: XCTestCase {
    private let routes: [DaemonRoute] = [.localDaemon, .remoteDaemon, .relay]

    func testTheThreeNativeMessagesAreToldApart() {
        // The only messages the Rust transport puts in `SurfaceError.Unavailable`.
        XCTAssertEqual(VaporClientError.transportFailure(nativeMessage: "HTTP request timed out", route: .localDaemon),
                       .requestTimedOut(.localDaemon))
        XCTAssertEqual(VaporClientError.transportFailure(nativeMessage: "could not connect to configured host", route: .remoteDaemon),
                       .transportUnavailable(.remoteDaemon))
        XCTAssertEqual(VaporClientError.transportFailure(nativeMessage: "local daemon unavailable", route: .localDaemon),
                       .transportUnavailable(.localDaemon))
        // A wrapped message still counts; anything unknown is treated as no connection.
        XCTAssertEqual(VaporClientError.transportFailure(nativeMessage: "Unavailable: HTTP request timed out", route: .relay),
                       .requestTimedOut(.relay))
        XCTAssertEqual(VaporClientError.transportFailure(nativeMessage: "", route: .relay), .transportUnavailable(.relay))
    }

    func testNativeTransportFailuresAfterSendLeaveTheOutcomeUnknown() {
        for route in routes {
            for message in ["HTTP request failed", "HTTP response interrupted", "HTTP response exceeds byte limit",
                            "session stopped", "session ended", "connection task stopped"] {
                XCTAssertEqual(VaporClientError.transportFailure(nativeMessage: message, route: route), .invalidResponse)
            }
        }
    }

    func testOnlyAURLSessionTimeoutBecomesTheTypedTimeout() {
        XCTAssertEqual(VaporClientError.transportFailure(URLError(.timedOut), route: .localDaemon), .requestTimedOut(.localDaemon))
        XCTAssertNil(VaporClientError.transportFailure(URLError(.cannotConnectToHost), route: .localDaemon))
        XCTAssertNil(VaporClientError.transportFailure(URLError(.networkConnectionLost), route: .relay))
    }

    func testATimeoutSaysTheDaemonDidNotAnswerAndNeverThatItWasUnreachable() {
        XCTAssertEqual(VaporClientError.requestTimedOut(.localDaemon).errorDescription,
                       "vapord on this Mac was reached but did not answer in time.")
        for route in routes {
            let text = VaporClientError.requestTimedOut(route).errorDescription ?? ""
            XCTAssertFalse(text.isEmpty)
            XCTAssertFalse(text.contains("Could not connect"), text)
            XCTAssertFalse(text.contains("configured host"), text)
        }
    }

    func testAFailedConnectionNamesWhatItCouldNotReach() {
        XCTAssertEqual(VaporClientError.transportUnavailable(.localDaemon).errorDescription,
                       "Could not connect to vapord on this Mac. It may not be running.")
        XCTAssertEqual(VaporClientError.transportUnavailable(.relay).errorDescription, "Could not connect to vapor.town.")
        var seen = Set<String>()
        for route in routes {
            let text = VaporClientError.transportUnavailable(route).errorDescription ?? ""
            XCTAssertTrue(text.hasPrefix("Could not connect"), text)
            XCTAssertFalse(text.contains("configured host"), text)
            seen.insert(text)
            seen.insert(VaporClientError.requestTimedOut(route).errorDescription ?? "")
        }
        XCTAssertEqual(seen.count, 6, "each route and each failure has its own sentence")
    }

    func testBothAreTemporary() {
        for route in routes {
            XCTAssertTrue(VaporClientError.transportUnavailable(route).isTemporaryTransportFailure)
            XCTAssertTrue(VaporClientError.requestTimedOut(route).isTemporaryTransportFailure)
        }
        XCTAssertFalse(VaporClientError.invalidResponse.isTemporaryTransportFailure)
    }

    func testTheRouteFollowsTheConnectionMode() {
        XCTAssertEqual(RelayConnectionMode.local(.defaultLocal).route, .localDaemon)
        XCTAssertEqual(RelayConnectionMode.local(DaemonEndpoint.parse("http://studio.example:7845")!).route, .remoteDaemon)
        XCTAssertEqual(RelayConnectionMode.cloudRelay(baseURL: RelayConnectionMode.defaultCloudRelayURL, token: "fixture").route, .relay)
    }

    func testRetryGapGrowsWithConsecutiveFailuresAndStopsAtFiveMinutes() {
        XCTAssertEqual(UsageFreshnessFormatter.retryGapSecs(consecutiveFailures: 0), 0)
        XCTAssertEqual(UsageFreshnessFormatter.retryGapSecs(consecutiveFailures: 1), 60)
        XCTAssertEqual(UsageFreshnessFormatter.retryGapSecs(consecutiveFailures: 2), 120)
        XCTAssertEqual(UsageFreshnessFormatter.retryGapSecs(consecutiveFailures: 3), 300)
        XCTAssertEqual(UsageFreshnessFormatter.retryGapSecs(consecutiveFailures: 40), 300)
        XCTAssertEqual(UsageFreshnessFormatter.retryGapSecs(consecutiveFailures: -1), 0)

        // The gate the automatic sync passes: the usual gap, or the wider one after failures.
        func may(_ sinceLast: UInt64, failures: Int) -> Bool {
            UsageFreshnessFormatter.mayAttemptAutoSync(lastAttemptSecs: 1_000, nowSecs: 1_000 + sinceLast, minGapSecs: 60,
                                                       consecutiveFailures: failures)
        }
        XCTAssertFalse(may(59, failures: 0))
        XCTAssertTrue(may(60, failures: 0))
        XCTAssertTrue(may(60, failures: 1))
        XCTAssertFalse(may(119, failures: 2))
        XCTAssertTrue(may(120, failures: 2))
        XCTAssertFalse(may(299, failures: 3))
        XCTAssertTrue(may(300, failures: 9))
        XCTAssertTrue(UsageFreshnessFormatter.mayAttemptAutoSync(lastAttemptSecs: 0, nowSecs: 5, minGapSecs: 60, consecutiveFailures: 3),
                      "nothing was tried yet")
        XCTAssertFalse(UsageFreshnessFormatter.mayAttemptAutoSync(lastAttemptSecs: 1_000, nowSecs: 990, minGapSecs: 60,
                                                                  consecutiveFailures: 0), "a clock that went back waits")

        // A gateway that gave up waiting is an unanswered request, like a timeout here.
        XCTAssertTrue(VaporClientError.httpError(statusCode: 504, message: "").isGatewayTimeout)
        XCTAssertTrue(VaporClientError.httpError(statusCode: 408, message: "").isGatewayTimeout)
        XCTAssertFalse(VaporClientError.httpError(statusCode: 502, message: "").isGatewayTimeout)
        XCTAssertFalse(VaporClientError.requestTimedOut(.relay).isGatewayTimeout)
        XCTAssertEqual(UsageFreshnessFormatter.slowAfterTimeouts, 2)
    }
}

#if os(macOS) || os(iOS)
/// Fails every request the way `URLSession` does when the daemon accepts the connection and
/// then does not answer.
private final class TimeoutFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let code: URLError.Code = request.url?.path.contains("dispatch") == true ? .timedOut : .cannotConnectToHost
        client?.urlProtocol(self, didFailWithError: URLError(code))
    }
    override func stopLoading() {}
}

extension TransportFailureTests {
    func testAURLSessionTimeoutReachesTheCallerAsTheTypedTimeout() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TimeoutFixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = VaporClient(mode: .local(.defaultLocal), session: session)
        do {
            _ = try await client.dispatchTask(DispatchRequest(prompt: "slow", provider: .claude))
            XCTFail("the request must fail")
        } catch let error as VaporClientError {
            XCTAssertEqual(error, .requestTimedOut(.localDaemon))
        }
        // Any other transport error is left as `URLSession` reported it.
        do {
            _ = try await client.fetchProjects()
            XCTFail("the request must fail")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .cannotConnectToHost)
        }
    }
}
#endif
