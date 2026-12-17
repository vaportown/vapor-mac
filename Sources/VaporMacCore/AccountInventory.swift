// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// An import receipt carries source and eligibility even when a login cannot be routed.
public struct AccountInventoryEntry: Codable, Equatable, Hashable, Sendable {
    public let provider: ProviderKind
    public let accountId: String?
    public let source: String
    public let status: String
    public let reason: String?

    enum CodingKeys: String, CodingKey {
        case provider, source, status, reason
        case accountId = "account_id"
    }
}

public extension ImportAccountsResponse {
    /// Discovery identifies the local profile, even if Google is signed out.
    /// Only the subsequent native login observation confirms the identity.
    var includesAntigravityProfile: Bool {
        if let inventory {
            return inventory.contains { entry in
                entry.provider == .antigravity && entry.source == "local" && entry.accountId == "antigravity:local"
                    && (entry.status == "existing" || entry.status == "imported")
            }
        }
        return imported.contains { $0.provider == .antigravity && $0.id == "antigravity:local" } || skipped.contains("antigravity:local")
    }

    func replacingReceipt(for id: String, with receipt: ImportAccountsResponse) -> ImportAccountsResponse {
        guard let updates = receipt.inventory, updates.count == 1, let update = updates.first,
              update.source == "managed", update.provider == .codex,
              update.accountId == id || (update.status == "alias" && receipt.skipped.contains(id)) else { return self }
        var rows = inventory ?? []
        if let prior = rows.firstIndex(where: { $0.accountId == id && $0.source == "managed" && $0.status != "alias" }) {
            rows[prior] = update
        } else if !rows.contains(update) {
            rows.append(update)
        }
        let added = imported.filter { $0.id != id } + receipt.imported.filter { $0.id == id }
        return ImportAccountsResponse(imported: added, skipped: skipped, inventory: rows)
    }

    var summary: String {
        guard let inventory, !inventory.isEmpty else {
            if imported.isEmpty && skipped.isEmpty { return "No local logins found." }
            return "\(imported.count) added · \(skipped.count) already known"
        }
        var parts: [String] = []
        for (status, title) in [("imported", "added"), ("existing", "already synced"), ("unavailable", "unavailable"), ("alias", "duplicate")] {
            let count = inventory.filter { $0.status == status }.count
            if count > 0 { parts.append("\(count) \(title)") }
        }
        return parts.isEmpty ? "Vapor finished checking provider logins." : parts.joined(separator: " · ")
    }

    /// Receipts identify aliases by their canonical account. An alias for the same
    /// provider alone cannot prove which profile was just signed in.
    func profileRegistrationIssue(provider: ProviderKind, accountId: String) -> String? {
        guard let inventory else { return nil }
        let profiles = inventory.filter { $0.provider == provider && $0.source == "vapor_profile" }
        let exact = profiles.filter { $0.accountId == accountId }
        if let blocked = exact.first(where: { $0.status == "unavailable" }) {
            return "This login is unavailable. " + AccountAvailability.guidance(for: blocked.reason)
        }
        if exact.contains(where: { ["existing", "imported"].contains($0.status) }) { return nil }
        if profiles.contains(where: { $0.status == "alias" }) {
            return "Vapor found a duplicate login. Open Logins to check the matching harness."
        }
        return "Open Logins to see which harnesses are ready."
    }

    var recoveryNotes: [String] {
        let notes = (inventory ?? []).filter { $0.status == "unavailable" }.map { row in
            "\(row.provider.displayName) · \(AccountAvailability.guidance(for: row.reason))"
        }
        return Array(Set(notes)).sorted()
    }
}

public extension AccountRecord {
    /// A host can retain a signed-out profile after its last session ends.
    /// A configured profile or a managed login reporting a limit can recover.
    var isPreviousLogin: Bool {
        provider == .codex && configDir == nil && id.hasPrefix("codex:managed:")
            && readiness == .signedOut
    }
}

public enum AccountAvailability {
    public static func guidance(for reason: String?) -> String {
        switch reason {
        case "other_machine": return "Use the assigned Mac or change the assignment in the account manager."
        case "busy": return "Wait for the active session to finish."
        case "qualification_expired": return "Choose Verify login next to the work login on its assigned Mac."
        case "needs_reconciliation": return "Reconcile this login in the account manager on the assigned Mac."
        case "quota_limited": return "Wait for the provider quota to reset."
        case "authority_offline": return "Start the account manager on the assigned Mac."
        case "duplicate": return "Use the existing harness for this login."
        case "identity_unverified": return "Check which Codex login is signed in on the Mac that runs your sessions."
        case "reserve_held": return "Choose another provider or wait for the account manager to release its reserve."
        case "signed_out": return "Sign in with the provider on the Mac that runs your sessions."
        default: return "Check this login on the Mac that runs your sessions."
        }
    }

    /// Host-reported availability after applying the current ordinary usage window.
    public static func isReady(_ account: AccountRecord, now: UInt64) -> Bool {
        account.readiness.isReady && !ordinaryQuotaExhausted(account, now: now)
    }

    public static func ordinaryQuotaExhausted(_ account: AccountRecord, now: UInt64) -> Bool {
        guard account.provider == .codex || account.provider == .claude,
              let usage = account.usage, usage.observedAtSecs <= now, now - usage.observedAtSecs <= 900 else { return false }
        return [usage.fiveHour, usage.weekly].compactMap { $0 }.contains {
            $0.used >= 10_000 && ($0.resetsAtSecs ?? 0) > now
        }
    }

    public static func managedReason(for account: AccountRecord) -> String? {
        let prefix = "Managed profile: "
        guard account.id.hasPrefix("codex:managed:"), account.provider == .codex,
              case .limited(_, let reason) = account.readiness, reason.hasPrefix(prefix) else { return nil }
        return String(reason.dropFirst(prefix.count))
    }

    public static func recovery(for account: AccountRecord, now: UInt64) -> String? {
        if account.isPreviousLogin { return nil }
        if let reason = managedReason(for: account) { return guidance(for: reason) }
        switch account.readiness {
        case .signedOut: return guidance(for: "signed_out")
        case .held(let reason), .limited(_, let reason):
            if reason == "Local login unavailable" { return guidance(for: "signed_out") }
            if reason == "Claude sign-in unverified" {
                return "Run Claude Code or sign in on the Mac that runs your sessions to verify this login."
            }
            if reason == "Local seat identity unavailable" { return guidance(for: "identity_unverified") }
            if reason == "Duplicate provider seat" || reason == "Managed profile: duplicate" {
                return guidance(for: "duplicate")
            }
            if ["other_machine", "busy", "qualification_expired", "needs_reconciliation", "quota_limited", "authority_offline", "unavailable"].contains(reason) {
                return guidance(for: reason)
            }
            if account.readiness.isHeld { return "Resume routing in the login menu when this login can take work." }
            return "Wait for the provider quota to reset or choose another provider."
        case .unknown: return guidance(for: nil)
        case .ready:
            return ordinaryQuotaExhausted(account, now: now) ? guidance(for: "quota_limited") : nil
        }
    }
}
