// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import Foundation

public enum VaporPluginNavigation {
    public static func permits(document: URL?, target: URL?, method: String?, mainFrame: Bool) -> Bool {
        guard mainFrame, method == "GET", let document, document.scheme == "vapor-plugin",
              let target, target.absoluteString == document.absoluteString else { return false }
        return true
    }
}
