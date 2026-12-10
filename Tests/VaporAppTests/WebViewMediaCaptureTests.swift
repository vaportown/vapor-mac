// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import WebKit
import XCTest
@testable import VaporUI

/// The app's web views deny every page's request for the microphone or the camera; audio is
/// captured only by the speech service. No web view is opened here: the delegate's answer and
/// its presence are checked, and `scripts/check-capture-entries.py` refuses a file that makes a
/// web view without them.
@MainActor
final class WebViewMediaCaptureTests: XCTestCase {
    func testThePluginWebViewDeniesMediaCapture() {
        XCTAssertEqual(VaporPluginSchemeHandler.mediaCaptureDecision, .deny)
        let handler = VaporPluginSchemeHandler()
        XCTAssertTrue(handler.responds(to: NSSelectorFromString("webView:requestMediaCapturePermissionForOrigin:initiatedByFrame:type:decisionHandler:")))
    }
}
