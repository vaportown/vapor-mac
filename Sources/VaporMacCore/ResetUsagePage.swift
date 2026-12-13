// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

extension ClaimResetResponse {
    public func matches(_ row: AccountRecord) -> Bool {
        !row.id.isEmpty && SessionIdentity.same(accountId, row.id) && provider == row.provider
            && SessionIdentity.same(provider.rawValue, row.provider.rawValue)
    }

    /// The provider can suggest its usage page. Open a known destination only
    /// after the person chooses it, never a URL assembled from a relay reply.
    public func usagePage(for row: AccountRecord) -> URL? {
        guard matches(row), !["restored", "submitted"].contains(status), let claimUrl else { return nil }
        let page: String
        switch provider {
        case .claude: page = "https://claude.ai/settings/usage"
        case .codex: page = "https://chatgpt.com/codex/settings/usage"
        default: return nil
        }
        guard SessionIdentity.same(claimUrl, page) || SessionIdentity.same(claimUrl, page + "/") else { return nil }
        return URL(string: page)
    }
}
