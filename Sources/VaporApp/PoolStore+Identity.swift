// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporMacCore

/// Which login an account row is, by email where this Mac can tell.
extension PoolStore {
    private static let rememberedEmailsKey = "vapor.accounts.rememberedEmails"

    func accountTitle(_ account: AccountRecord) -> String {
        accountTitle(account, at: nowSecs)
    }

    func accountTitle(_ account: AccountRecord, at nowSecs: UInt64) -> String {
        let local = connectionMode.isLocalLoopback
        if local, let managed = trailRunways.managedLabel(for: account, at: nowSecs) {
            return AccountDisplayFormatter.cleanLabel(managed)
        }
        if local, account.provider == .claude, let email = claudeEmails[account.id] { return email }
        if local, let email = trailRunways.nativeLogin(for: account, at: nowSecs)?.email ?? rememberedEmail(account) {
            return email
        }
        return AccountDisplayFormatter.cleanLabel(account.label)
    }

    /// Claude Code records each profile's email beside its settings.
    func loadClaudeEmails() async {
        guard connectionMode.isLocalLoopback else { return claudeEmails = [:] }
        let profiles = state.filteredAccounts
            .filter { $0.provider == .claude && $0.hostId == nil }
            .map { ($0.id, $0.configDir) }
        let home = NSHomeDirectory()
        let found = await Task.detached {
            profiles.reduce(into: [String: String]()) { emails, profile in
                emails[profile.0] = AccountPresentation.claudeEmail(configDir: profile.1, homeDirectory: home)
            }
        }.value
        if claudeEmails != found { claudeEmails = found }
    }

    /// The daemon reports a Codex email only briefly after reading it. Keep it for as long
    /// as the profile's login file is unchanged, so the row does not fall back to "Codex".
    func rememberEmails() {
        let defaults: UserDefaults = identityDefaults
        var remembered = defaults.dictionary(forKey: Self.rememberedEmailsKey) as? [String: [String]] ?? [:]
        let before = remembered
        for account in state.filteredAccounts {
            guard let email = trailRunways.nativeLogin(for: account, at: nowSecs)?.email,
                  let stamp = Self.loginStamp(account) else { continue }
            remembered[account.id] = [email, stamp]
        }
        if remembered != before { defaults.set(remembered, forKey: Self.rememberedEmailsKey) }
    }

    private func rememberedEmail(_ account: AccountRecord) -> String? {
        let defaults: UserDefaults = identityDefaults
        guard account.provider == .codex, !account.id.hasPrefix("codex:managed:"),
              let value = (defaults.dictionary(forKey: Self.rememberedEmailsKey) as? [String: [String]])?[account.id],
              value.count == 2, value[1] == Self.loginStamp(account) else { return nil }
        return value[0]
    }

    /// Modification time of the login file; its contents are never read.
    private static func loginStamp(_ account: AccountRecord) -> String? {
        guard account.provider == .codex, let dir = account.configDir,
              let date = try? FileManager.default.attributesOfItem(atPath: dir + "/auth.json")[.modificationDate] as? Date
        else { return nil }
        return String(date.timeIntervalSince1970)
    }
}
