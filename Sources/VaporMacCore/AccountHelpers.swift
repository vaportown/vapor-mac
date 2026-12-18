// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// Login IDs share the daemon’s email rules. Profile folder slugs have a 32-character limit.
public enum AccountSlug {
    public static let maxLength = 32
    public static let fallbackSlug = "account"

    /// Short prefix used for default harness IDs (`claude`, `codex`, `agy`).
    public static func providerIdPrefix(_ provider: ProviderKind) -> String {
        switch provider {
        case .claude: "claude"
        case .codex: "codex"
        case .antigravity: "agy"
        case .unknown(let raw): raw
        }
    }

    /// Deterministically turns an email address into a short, readable slug
    /// (for example `alice@example.com` -> `alice-example`, `ops@mail.example` -> `ops-mail`).
    /// Drops the final top-level domain label when a dot is present. Returns `nil` for non-email input.
    public static func slugifyEmail(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count <= 254, trimmed.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        let parts = trimmed.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let local = String(parts[0])
        let domain = String(parts[1])
        guard !local.isEmpty, !domain.isEmpty,
              !domain.hasPrefix("."), !domain.hasSuffix("."), !domain.contains("..") else {
            return nil
        }
        let host: String
        if let dot = domain.lastIndex(of: "."), dot > domain.startIndex {
            host = String(domain[..<dot])
        } else {
            host = domain
        }
        func hasAsciiAlnum(_ s: String) -> Bool {
            s.unicodeScalars.contains { ($0.value >= 48 && $0.value <= 57) || ($0.value >= 65 && $0.value <= 90) || ($0.value >= 97 && $0.value <= 122) }
        }
        guard hasAsciiAlnum(local), hasAsciiAlnum(host) else { return nil }
        return sanitize("\(local)-\(host)", limit: 254)
    }

    /// Builds a collision-free default harness ID from `email` (e.g. `agy:alice-example`).
    public static func defaultHarnessId(provider: ProviderKind, email: String, existingIds: Set<String> = []) -> String? {
        guard let slug = slugifyEmail(email) else { return nil }
        let base = "\(providerIdPrefix(provider)):\(slug)"
        var id = base
        var suffix = 2
        while existingIds.contains(id) {
            id = "\(base)-\(suffix)"
            suffix += 1
        }
        return id
    }

    /// Converts an arbitrary label (e.g., email or display name) into a safe `[a-z0-9-]` slug
    /// of at most 32 characters, deduplicating against `existingIds` with `-2`, `-3`, etc.
    public static func slugify(_ label: String, existingIds: Set<String> = []) -> String {
        let base = sanitize(label)
        if !existingIds.contains(base) {
            return base
        }

        var suffix = 2
        while true {
            let suffixStr = "-\(suffix)"
            let allowedBaseLen = max(1, maxLength - suffixStr.count)
            var prefix = String(base.prefix(allowedBaseLen))
            while prefix.hasSuffix("-") {
                prefix.removeLast()
            }
            if prefix.isEmpty {
                prefix = String(fallbackSlug.prefix(allowedBaseLen))
            }
            let candidate = prefix + suffixStr
            if !existingIds.contains(candidate) {
                return candidate
            }
            suffix += 1
        }
    }

    private static func sanitize(_ raw: String, limit: Int = maxLength) -> String {
        let lower = raw.lowercased()
        var out = ""
        out.reserveCapacity(min(lower.count, maxLength))
        var lastWasDash = false

        for scalar in lower.unicodeScalars {
            let isAsciiLower = scalar.value >= 97 && scalar.value <= 122
            let isAsciiDigit = scalar.value >= 48 && scalar.value <= 57
            if isAsciiLower || isAsciiDigit {
                out.unicodeScalars.append(scalar)
                lastWasDash = false
            } else if !out.isEmpty && !lastWasDash {
                out.append("-")
                lastWasDash = true
            }
        }

        while out.hasSuffix("-") {
            out.removeLast()
        }

        if out.count > limit {
            out = String(out.prefix(limit))
            while out.hasSuffix("-") {
                out.removeLast()
            }
        }

        return out.isEmpty ? fallbackSlug : out
    }
}

/// Errors produced when building an isolated terminal login plan.
public enum ProfileLoginError: Error, Equatable, LocalizedError, Sendable {
    case unsupportedProvider(ProviderKind)

    public var errorDescription: String? {
        switch self {
        case .unsupportedProvider(.antigravity):
            return "Antigravity uses a single local login per host and does not support isolated multi-profile login. Sign in directly with the Antigravity CLI."
        case .unsupportedProvider(let provider):
            return "Provider '\(provider.rawValue)' does not support isolated terminal profile login."
        }
    }
}

/// Isolated profile directory and one-shot zsh login script for adding a Claude or Codex account.
public struct ProfileLoginPlan: Equatable, Hashable, Sendable {
    public let provider: ProviderKind
    public let slug: String
    public let accountId: String
    public let profileDir: String
    public let completionMarkerPath: String
    public let envVarName: String
    public let loginCommand: String
    public let scriptContents: String

    public init(
        provider: ProviderKind,
        slug: String,
        accountId: String,
        profileDir: String,
        completionMarkerPath: String? = nil,
        envVarName: String,
        loginCommand: String,
        scriptContents: String
    ) {
        self.provider = provider
        self.slug = slug
        self.accountId = accountId
        self.profileDir = profileDir
        self.completionMarkerPath = completionMarkerPath ?? "\(profileDir)/.vapor-login-complete-\(UUID().uuidString.lowercased())"
        self.envVarName = envVarName
        self.loginCommand = loginCommand
        self.scriptContents = scriptContents
    }

    /// Builds an isolated profile login plan for Claude or Codex.
    /// Rejects Antigravity and unknown providers with `ProfileLoginError.unsupportedProvider`.
    public static func build(
        provider: ProviderKind,
        label: String,
        homeDirectory: String,
        existingIds: Set<String> = [],
        operation: UUID = UUID()
    ) throws -> ProfileLoginPlan {
        let envVarName: String
        let loginCommand: String
        switch provider {
        case .claude:
            envVarName = "CLAUDE_CONFIG_DIR"
            loginCommand = "claude auth login"
        case .codex:
            envVarName = "CODEX_HOME"
            loginCommand = "codex -c 'cli_auth_credentials_store=\"file\"' login"
        case .antigravity, .unknown:
            throw ProfileLoginError.unsupportedProvider(provider)
        }

        // Normalize existingIds so both bare slugs and "<provider>:<slug>" forms prevent collisions.
        let prefix = "\(provider.rawValue):"
        var existingSlugs = Set<String>()
        for id in existingIds {
            if id.hasPrefix(prefix) {
                existingSlugs.insert(String(id.dropFirst(prefix.count)))
            } else {
                existingSlugs.insert(id)
            }
        }

        let slug = AccountSlug.slugify(label, existingIds: existingSlugs)
        let normalizedHome = homeDirectory.hasSuffix("/")
            ? String(homeDirectory.dropLast())
            : homeDirectory
        let profileDir = "\(normalizedHome)/.config/vapor/profiles/\(provider.rawValue)/\(slug)"
        let markerPath = "\(profileDir)/.vapor-login-complete-\(operation.uuidString.lowercased())"
        let setup = verifiedLoginCommand(profileDir: profileDir, marker: markerPath, env: envVarName,
                                         login: loginCommand, provider: provider)
        let script = """
        #!/bin/zsh -l
        trap 'rm -f "$0"' EXIT
        \(setup) && echo "Sign-in complete. Return to Vapor."
        """

        return ProfileLoginPlan(
            provider: provider,
            slug: slug,
            accountId: "\(provider.rawValue):\(slug)",
            profileDir: profileDir,
            completionMarkerPath: markerPath,
            envVarName: envVarName,
            loginCommand: loginCommand,
            scriptContents: script + "\n"
        )
    }

    /// The copied command and the guided Terminal use identical sign-in verification.
    public var terminalCommand: String {
        Self.verifiedLoginCommand(profileDir: profileDir, marker: completionMarkerPath, env: envVarName,
                                  login: loginCommand, provider: provider)
    }

    private static func verifiedLoginCommand(profileDir: String, marker: String, env: String, login: String,
                                             provider: ProviderKind) -> String {
        let directory = URL(fileURLWithPath: profileDir)
        let markerName = URL(fileURLWithPath: marker).lastPathComponent
        let ownerName = markerName.replacingOccurrences(of: "-complete-", with: "-owner-")
        let home = directory.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let status = provider == .codex
            ? "codex -c 'cli_auth_credentials_store=\"file\"' login status"
            : "claude auth status"
        // Descend from the physical home. Relative creation stays anchored to the
        // checked working directory even if a parent path is renamed concurrently.
        return """
        (
          set -u
          umask 077
          cd -P \(shellSingleQuote(home.path)) || exit 1
          descend() {
            expected="$(pwd -P)/$1"
            [ ! -L "$1" ] && cd -P "./$1" && [ "$(pwd -P)" = "$expected" ]
          }
          for part in .config vapor profiles \(shellSingleQuote(provider.rawValue)); do
            [ ! -L "$part" ] || exit 1
            if [ ! -d "$part" ]; then mkdir -m 700 "$part" || [ -d "$part" ] || exit 1; fi
            descend "$part" || exit 1
          done
          slug=\(shellSingleQuote(directory.lastPathComponent))
          owner=\(shellSingleQuote(ownerName))
          receipt=\(shellSingleQuote(markerName))
          if mkdir -m 700 "$slug" 2>/dev/null; then
            descend "$slug" || exit 1
            (set -C; : > "$owner") || exit 1
          else
            descend "$slug" && [ ! -L "$owner" ] && [ -f "$owner" ] || {
              echo "That profile already exists. Return to Vapor and choose a new nickname." >&2
              exit 1
            }
          fi
          export \(env)="$(pwd -P)"
          \(login) && \(status) >/dev/null 2>&1 || exit 1
          [ ! -L "$receipt" ] && { [ -f "$receipt" ] || (set -C; : > "$receipt"); }
        )
        """
    }

    public var hasCompletedLogin: Bool {
        let directory = URL(fileURLWithPath: profileDir)
        let physicalHome = directory.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().resolvingSymlinksInPath()
        let trusted = physicalHome.appendingPathComponent(".config/vapor/profiles")
            .appendingPathComponent(provider.rawValue).appendingPathComponent(slug)
        let fm = FileManager.default
        func regular(_ name: String) -> Bool {
            let path = trusted.appendingPathComponent(name)
            return path.resolvingSymlinksInPath().path == path.path
                && (try? fm.attributesOfItem(atPath: path.path)[.type] as? FileAttributeType) == .typeRegular
        }
        let receipt = URL(fileURLWithPath: completionMarkerPath).lastPathComponent
        return regular(receipt) && regular(receipt.replacingOccurrences(of: "-complete-", with: "-owner-"))
    }

    /// Reads an optional human-friendly email or username written by `claude auth login` or `codex login`
    /// inside `profileDir` so users don't even have to type a label before signing in.
    public static func extractDiscoveredIdentity(profileDir: String, provider: ProviderKind) -> String? {
        let fm = FileManager.default
        if provider == .claude {
            let claudeJSON = "\(profileDir)/.claude.json"
            if let data = fm.contents(atPath: claudeJSON),
               let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let oauth = root["oauthAccount"] as? [String: Any] {
                if let email = oauth["emailAddress"] as? String, !email.isEmpty {
                    return email
                }
                if let name = oauth["displayName"] as? String, !name.isEmpty {
                    return name
                }
            }
        }
        return nil
    }

    /// Returns existing profile directory slugs under `~/.config/vapor/profiles/<provider>`
    /// so auto-generated slugs never collide with leftover directories on disk.
    public static func existingProfileSlugs(
        provider: ProviderKind,
        homeDirectory: String
    ) -> Set<String> {
        let normalizedHome = homeDirectory.hasSuffix("/")
            ? String(homeDirectory.dropLast())
            : homeDirectory
        let parent = "\(normalizedHome)/.config/vapor/profiles/\(provider.rawValue)"
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: parent) else {
            return []
        }
        return Set(entries.filter { !$0.hasPrefix(".") })
    }

    /// Escapes a string safely for single-quoted zsh/sh literals.
    public static func shellSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// Human-friendly account label cleanup (removes noisy internal `(local)` / `(default)` suffixes).
public enum AccountDisplayFormatter {
    public static func cleanLabel(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for suffix in [" (local)", " (default)"] {
            if trimmed.lowercased().hasSuffix(suffix) {
                let stripped = String(trimmed.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
                if !stripped.isEmpty {
                    return stripped
                }
            }
        }
        return trimmed
    }

    public static func isSystemLogin(_ raw: String) -> Bool {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.hasSuffix(" (local)") || lower.hasSuffix(" (default)")
    }
}

/// Fixed-path local `vapord` discovery and macOS App Translocation / DMG mount detection.
public enum LocalDaemonDiscovery {
    /// The `vapor`/`vapord` release this app installs. Its tag is immutable, so the
    /// installer script and the checksummed archive it fetches can't change under users.
    public static let pinnedRelease = "v0.7.70"

    /// The packaged app and the public installer use the same host checks. An unbundled
    /// development executable can retrieve its own released installer before running it.
    public static var installCommand: String {
        hostInstallCommand(resourceDirectory: Bundle.main.resourceURL)
    }

    static func hostInstallCommand(resourceDirectory: URL?, startNewHost: Bool = false) -> String {
        let arguments = "--host-only --vapor-version \(pinnedRelease)" + (startNewHost ? " --start-new-host" : "")
        if let script = resourceDirectory?.appendingPathComponent("install-vapor.sh"),
           FileManager.default.isReadableFile(atPath: script.path) {
            return "/bin/sh \(ProfileLoginPlan.shellSingleQuote(script.path)) \(arguments)"
        }
        let url = "https://raw.githubusercontent.com/vaportown/vapor-mac/v\(VaporMacVersion.current)/scripts/install.sh"
        return #"(set -e; stage=$(mktemp -d); trap 'rm -rf "$stage"' EXIT; curl -fsSL \#(url) -o "$stage/install.sh"; /bin/sh "$stage/install.sh" \#(arguments))"#
    }

    public static var updateCommand: String { installCommand }
    public static var legacyUpdateCommand: String { installCommand }

    private struct HostVersion: Sendable {
        let number: (Int, Int, Int)
        let isPrerelease: Bool

        init?(_ value: String?) {
            guard let value, !value.isEmpty, value.utf8.count <= 128 else { return nil }
            // Keep empty fields so leading or trailing separators fail validation.
            let build = value.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)
            let release = build[0].split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            let parts = release[0].split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 3, let major = Self.component(parts[0]), let minor = Self.component(parts[1]),
                  let patch = Self.component(parts[2]), build.dropFirst().allSatisfy(Self.validIdentifiers),
                  release.dropFirst().allSatisfy(Self.validIdentifiers) else { return nil }
            number = (major, minor, patch)
            isPrerelease = release.count == 2
        }

        private static func component(_ text: Substring) -> Int? {
            // Cloud Relay compares version components as JavaScript safe integers.
            guard !text.isEmpty, text.first != "0" || text == "0", text.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let number = Int(text), number <= 9_007_199_254_740_991 else { return nil }
            return number
        }

        private static func validIdentifiers(_ text: Substring) -> Bool {
            text.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { part in
                !part.isEmpty && part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
            }
        }

        func meets(_ minimum: (Int, Int, Int)) -> Bool {
            number > minimum || (number == minimum && !isPrerelease)
        }

        var supportsPairedFuel: Bool { !isPrerelease && meets((0, 7, 2)) }
    }

    private static let installerVersion = HostVersion(String(pinnedRelease.dropFirst()))

    public static func needsAccountDiscoveryUpdate(_ version: String?) -> Bool {
        needsUpdate(HostVersion(version))
    }

    private static func needsUpdate(_ current: HostVersion?) -> Bool {
        guard let current, let installerVersion else { return false }
        return !current.meets(installerVersion.number)
    }

    public static func updateMessage(for version: String?) -> String? {
        guard let version else { return nil }
        let current = HostVersion(version)
        if needsUpdate(current) {
            return "Update vapord from \(version) to \(pinnedRelease). Finish active sessions and jobs, then stop your local host before updating."
        }
        if current?.supportsPairedFuel == true { return nil }
        return "Managing shared fuel from a paired device requires a stable Vapor host 0.7.2 or later. Use vapor mission pool and vapor mission share directly on this host."
    }

    /// For daemons that publish no feature list: the version is at least `minimum`.
    static func legacyMeets(_ version: String?, _ minimum: (Int, Int, Int), stableOnly: Bool = false) -> Bool {
        guard let current = HostVersion(version), !(stableOnly && current.isPrerelease) else { return false }
        return current.meets(minimum)
    }

    public static func supportsAccountDiscovery(_ version: String?) -> Bool? {
        HostVersion(version)?.meets((0, 6, 6))
    }

    /// Self-deleting zsh script launched in Terminal.app to install `vapor` & `vapord`.
    public static func installScript(updating: Bool = false) -> String {
        let command = hostInstallCommand(resourceDirectory: Bundle.main.resourceURL, startNewHost: !updating)
        let heading = updating
            ? "printf '%s\\n' 'After stopping the local host, you can rerun this command in Terminal:' \(ProfileLoginPlan.shellSingleQuote(command))"
            : "echo 'Installing Vapor daemon (vapord)...'"
        return """
        #!/bin/zsh -l
        trap 'rm -f "$0"' EXIT
        set -euo pipefail
        \(heading)
        \(command)
        """ + "\n"
    }

    /// Ordered fixed candidate paths for a locally installed `vapord` binary.
    public static func candidatePaths(homeDirectory: String) -> [String] {
        let normalizedHome = homeDirectory.hasSuffix("/")
            ? String(homeDirectory.dropLast())
            : homeDirectory
        return [
            "\(normalizedHome)/.local/bin/vapord",
            "/opt/homebrew/bin/vapord",
            "/usr/local/bin/vapord",
        ]
    }

    /// Returns the first executable candidate path, or `nil` if none exist.
    public static func findExecutable(
        homeDirectory: String,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> String? {
        candidatePaths(homeDirectory: homeDirectory).first(where: isExecutable)
    }

    /// Detects whether the app bundle is running from a mounted DMG (`/Volumes/...`)
    /// or macOS Gatekeeper App Translocation (`/AppTranslocation/...`).
    public static func isTranslocatedOrDMG(bundlePath: String) -> Bool {
        if bundlePath.hasPrefix("/Volumes/") {
            return true
        }
        if bundlePath.contains("/AppTranslocation/") {
            return true
        }
        return false
    }
}

/// Fixed-path local `vapor` CLI binary discovery for scaffolding and ejecting extensions.
public enum LocalVaporCLIDiscovery {
    /// Ordered fixed candidate paths for a locally installed `vapor` CLI binary.
    public static func candidatePaths(homeDirectory: String) -> [String] {
        let normalizedHome = homeDirectory.hasSuffix("/")
            ? String(homeDirectory.dropLast())
            : homeDirectory
        return [
            "\(normalizedHome)/.local/bin/vapor",
            "/opt/homebrew/bin/vapor",
            "/usr/local/bin/vapor",
        ]
    }

    /// Returns the first executable candidate path, or `nil` if none exist.
    public static func findExecutable(
        homeDirectory: String,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> String? {
        candidatePaths(homeDirectory: homeDirectory).first(where: isExecutable)
    }
}

/// Fixed-path local `vapor-browser` discovery and 1-click Terminal installer script.
public enum LocalBrowserDiscovery {
    public static let defaultBaseURL = URL(string: "http://127.0.0.1:7846")!

    /// Matches `Resources/Builtins/browser-release.json` (checked by `scripts/verify-repo.sh`).
    public static let pinnedVersion = "0.13.9"
    public static let installCommand = "curl -fsSL https://raw.githubusercontent.com/vaportown/vapor-browser/v\(pinnedVersion)/scripts/install.sh | sh -s -- --version \(pinnedVersion) --vapor-plugin && ~/.local/bin/vapor-browser service install"

    /// Ordered fixed candidate `.app` bundle paths for `VaporBrowser.app`.
    public static func candidateAppPaths(homeDir: String) -> [String] {
        let normalizedHome = normalizeHome(homeDir)
        return [
            "\(normalizedHome)/Applications/VaporBrowser.app",
            "/Applications/VaporBrowser.app",
        ]
    }

    /// Ordered fixed candidate executable paths for `vapor-browser`.
    /// Prefers a helper bundled inside `Vapor.app/Contents/Helpers/VaporBrowser.app` when present.
    public static func candidateBinaryPaths(homeDir: String, bundlePath: String? = nil) -> [String] {
        let normalizedHome = normalizeHome(homeDir)
        var paths: [String] = []
        if let bundlePath, !bundlePath.isEmpty {
            let normalizedBundle = normalizeHome(bundlePath)
            paths.append("\(normalizedBundle)/Contents/Helpers/VaporBrowser.app/Contents/MacOS/vapor-browser")
        }
        paths.append(contentsOf: [
            "\(normalizedHome)/Applications/VaporBrowser.app/Contents/MacOS/vapor-browser",
            "/Applications/VaporBrowser.app/Contents/MacOS/vapor-browser",
            "\(normalizedHome)/.local/bin/vapor-browser",
            "/opt/homebrew/bin/vapor-browser",
        ])
        return paths
    }

    /// Returns the first executable `vapor-browser` binary path, or `nil` if not installed.
    public static func findExecutable(
        homeDir: String,
        bundlePath: String? = nil,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> String? {
        candidateBinaryPaths(homeDir: homeDir, bundlePath: bundlePath).first(where: isExecutable)
    }

    /// Self-deleting zsh script launched in Terminal.app via `TerminalLauncher` to install Vapor Browser.
    public static func installScript() -> String {
        """
        #!/bin/zsh -l
        trap 'rm -f "$0"' EXIT
        echo "Installing Vapor Browser..."
        \(installCommand)
        """ + "\n"
    }

    /// Parses JSON stdout returned by `vapor-browser login` (`{"status":"done"|"cancelled","tabId":"..."}`).
    public static func parseLoginHandoffOutput(_ data: Data) -> (completed: Bool, tabId: String?) {
        guard !data.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return (completed: true, tabId: nil)
        }
        let status = (obj["status"] as? String)?.lowercased()
        let tabId = (obj["tabId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return (completed: status == nil || status == "done", tabId: tabId)
    }

    private static func normalizeHome(_ homeDir: String) -> String {
        homeDir.hasSuffix("/") ? String(homeDir.dropLast()) : homeDir
    }
}

/// Fixed-path discovery and manifest provisioning for bundled/local Vapor plugins
/// such as `vapor-plugin-claude-reset`.
public enum LocalPluginDiscovery {
    public static let claudeResetPluginName = "claude-reset"
    public static let browserPluginName = "browser"

    /// Health state of a `plugin.toml` manifest on disk.
    public enum ManifestHealth: Equatable, Sendable {
        case ok(executablePath: String)
        case translocated(executablePath: String)
        case stale(executablePath: String)
        case missing

        public var summaryLabel: String {
            switch self {
            case .missing: return "missing"
            case .ok: return "ok"
            case .stale: return "stale"
            case .translocated: return "translocated"
            }
        }

        public var needsRepair: Bool {
            switch self {
            case .ok: return false
            case .missing, .stale, .translocated: return true
            }
        }
    }

    /// Path to the `vapord` plugin manifest for `claude-reset`.
    public static func claudeResetManifestPath(homeDir: String) -> String {
        let normalizedHome = normalizePath(homeDir)
        return "\(normalizedHome)/.config/vapor/plugins/\(claudeResetPluginName)/plugin.toml"
    }

    /// Path to the `vapord` plugin manifest for `browser`.
    public static func browserManifestPath(homeDir: String) -> String {
        let normalizedHome = normalizePath(homeDir)
        return "\(normalizedHome)/.config/vapor/plugins/\(browserPluginName)/plugin.toml"
    }

    /// Inspects a `plugin.toml` manifest on disk to verify its `command` executable
    /// exists, is executable, and does not point into a DMG or AppTranslocation path.
    public static func inspectManifest(
        atPath path: String,
        readContents: (String) -> String? = { try? String(contentsOfFile: $0, encoding: .utf8) },
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> ManifestHealth {
        guard let contents = readContents(path) else {
            return .missing
        }
        guard let commandPath = extractFirstCommandPath(from: contents), !commandPath.isEmpty else {
            return .stale(executablePath: "")
        }
        if LocalDaemonDiscovery.isTranslocatedOrDMG(bundlePath: commandPath) {
            return .translocated(executablePath: commandPath)
        }
        // Absolute path: verify executable directly. Bare binary names rely on PATH.
        if commandPath.hasPrefix("/") {
            return isExecutable(commandPath) ? .ok(executablePath: commandPath) : .stale(executablePath: commandPath)
        }
        return .ok(executablePath: commandPath)
    }

    /// Extracts the first string element from `command = ["...", ...]`.
    public static func extractFirstCommandPath(from manifestContents: String) -> String? {
        for rawLine in manifestContents.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("command"),
                  let bracketStart = line.firstIndex(of: "["),
                  let firstQuote = line[bracketStart...].firstIndex(of: "\"") else {
                continue
            }
            let afterFirst = line.index(after: firstQuote)
            var result = ""
            var escaping = false
            for ch in line[afterFirst...] {
                if escaping {
                    result.append(ch)
                    escaping = false
                } else if ch == "\\" {
                    escaping = true
                } else if ch == "\"" {
                    return result
                } else {
                    result.append(ch)
                }
            }
        }
        return nil
    }

    /// Renders a valid `plugin.toml` manifest wiring `vapor-browser` MCP to `executablePath`.
    public static func renderBrowserManifest(executablePath: String) -> String {
        let escaped = executablePath
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return """
        name = "browser"
        command = ["\(escaped)", "mcp"]
        mode = "mcp"
        enabled = true
        """ + "\n"
    }

    /// Ordered fixed candidate executable paths for `vapor-plugin-claude-reset`.
    /// Prefers the helper bundled inside `Vapor.app/Contents/Helpers/VaporClaudeReset.app`.
    public static func candidateClaudeResetPaths(homeDir: String, bundlePath: String? = nil) -> [String] {
        let normalizedHome = normalizePath(homeDir)
        var paths: [String] = []
        if let bundlePath, !bundlePath.isEmpty {
            let normalizedBundle = normalizePath(bundlePath)
            paths.append("\(normalizedBundle)/Contents/Helpers/VaporClaudeReset.app/Contents/MacOS/vapor-plugin-claude-reset")
        }
        paths.append(contentsOf: [
            "\(normalizedHome)/Applications/VaporClaudeReset.app/Contents/MacOS/vapor-plugin-claude-reset",
            "/Applications/VaporClaudeReset.app/Contents/MacOS/vapor-plugin-claude-reset",
            "\(normalizedHome)/.local/bin/vapor-plugin-claude-reset",
            "/opt/homebrew/bin/vapor-plugin-claude-reset",
        ])
        return paths
    }

    /// Returns the first executable `vapor-plugin-claude-reset` binary path, or `nil` if unavailable.
    public static func findClaudeResetExecutable(
        homeDir: String,
        bundlePath: String? = nil,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> String? {
        candidateClaudeResetPaths(homeDir: homeDir, bundlePath: bundlePath).first(where: isExecutable)
    }

    /// Renders a valid `plugin.toml` manifest wiring `claim_reset:claude` to `executablePath`.
    public static func renderClaudeResetManifest(executablePath: String) -> String {
        let escaped = executablePath
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return """
        name = "claude-reset"
        command = ["\(escaped)"]
        mode = "hook"
        events = ["reset_eligible"]
        capabilities = ["claim_reset:claude"]
        timeout_secs = 90
        max_concurrency = 1
        enabled = true
        """ + "\n"
    }

    /// Returns true when `vapord` reported that no `claim_reset` plugin handler is loaded.
    public static func isMissingClaimResetHandler(status: String, reason: String?) -> Bool {
        guard status == "unavailable", let reason else { return false }
        return reason.localizedCaseInsensitiveContains("no claim_reset handler")
    }

    /// Returns true when Claude reset claiming needs an interactive `claude.ai` sign-in or verification.
    public static func needsClaudeResetSignIn(status: String, reason: String?) -> Bool {
        guard status == "not_claimed", let reason else { return false }
        let lower = reason.lowercased()
        return lower.contains("sign-in")
            || lower.contains("sign in")
            || lower.contains("login")
            || lower.contains("verification")
    }

    private static func normalizePath(_ path: String) -> String {
        path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}

/// Human-readable reset countdown formatting.
public enum DurationFormatter {
    /// Formats the remaining time until `resetsAtSecs` relative to `nowSecs`.
    public static func formatResetCountdown(resetsAtSecs: UInt64, nowSecs: UInt64) -> String {
        guard resetsAtSecs > nowSecs else {
            return "now"
        }
        return formatRemaining(seconds: resetsAtSecs - nowSecs)
    }

    /// Formats elapsed time since `startSecs` relative to `nowSecs` (e.g. `"now"`, `"12s"`, `"4m"`, `"2h 14m"`).
    public static func formatElapsed(since startSecs: UInt64, nowSecs: UInt64) -> String {
        guard nowSecs > startSecs else {
            return "now"
        }
        let elapsed = nowSecs - startSecs
        if elapsed < 60 {
            return "\(elapsed)s"
        }
        return formatRemaining(seconds: elapsed)
    }

    /// Formats a positive duration in seconds (e.g. `"2h 14m"`, `"45m"`, `"<1m"`, `"now"`).
    public static func formatRemaining(seconds: UInt64) -> String {
        if seconds == 0 {
            return "now"
        }
        if seconds < 60 {
            return "<1m"
        }
        let totalMinutes = seconds / 60
        if totalMinutes < 60 {
            return "\(totalMinutes)m"
        }
        let totalHours = totalMinutes / 60
        let remainingMinutes = totalMinutes % 60
        if totalHours < 24 {
            if remainingMinutes == 0 {
                return "\(totalHours)h"
            }
            return "\(totalHours)h \(remainingMinutes)m"
        }
        let days = totalHours / 24
        let remainingHours = totalHours % 24
        if remainingHours == 0 {
            return "\(days)d"
        }
        return "\(days)d \(remainingHours)h"
    }
}

/// Formats calm, live usage-freshness metadata and decides when background sync is needed.
public enum UsageFreshnessFormatter {
    /// Latest usage observation timestamp across accounts, falling back to `lastSnapshotAtSecs`.
    public static func latestSyncTimestamp(
        accounts: [AccountRecord],
        lastSnapshotAtSecs: UInt64?
    ) -> UInt64? {
        let maxObserved = accounts.compactMap { $0.usage?.observedAtSecs }.filter { $0 > 0 }.max()
        if let maxObserved {
            return maxObserved
        }
        if let snap = lastSnapshotAtSecs, snap > 0 {
            return snap
        }
        return nil
    }

    /// How long to wait before the next automatic sync after `consecutiveFailures` of them
    /// failed in a row: one minute, then two, then five. A daemon that is slow to answer
    /// is asked less often instead of once a minute without end.
    public static func retryGapSecs(consecutiveFailures: Int) -> UInt64 {
        switch consecutiveFailures {
        case ...0: return 0
        case 1: return 60
        case 2: return 120
        default: return 300
        }
    }

    /// Whether an automatic sync may start at `nowSecs`: not sooner after the last attempt
    /// than the usual gap, or the wider one that follows failures.
    public static func mayAttemptAutoSync(lastAttemptSecs: UInt64, nowSecs: UInt64, minGapSecs: UInt64,
                                          consecutiveFailures: Int) -> Bool {
        guard lastAttemptSecs > 0 else { return true }
        let gap = max(minGapSecs, retryGapSecs(consecutiveFailures: consecutiveFailures))
        return nowSecs > lastAttemptSecs && nowSecs - lastAttemptSecs >= gap
    }

    /// Request timeouts in a row before the interface says the daemon is answering slowly.
    public static let slowAfterTimeouts = 2

    /// How long after the last timeout the interface goes on saying so. Nothing may ask
    /// the daemon for work in the meantime, so the note cannot wait for an answer to clear it.
    public static let slowNoteSecs: UInt64 = 5 * 60

    /// True when a background usage sync should run automatically.
    public static func shouldAutoSync(
        accounts: [AccountRecord],
        lastSnapshotAtSecs: UInt64?,
        nowSecs: UInt64,
        maxAgeSecs: UInt64 = 45
    ) -> Bool {
        guard !accounts.isEmpty else { return false }
        let hasUnprobedReady = accounts.contains { $0.readiness.isReady && $0.usage == nil }
        if hasUnprobedReady {
            return true
        }
        guard let latest = latestSyncTimestamp(accounts: accounts, lastSnapshotAtSecs: lastSnapshotAtSecs) else {
            return true
        }
        guard nowSecs > latest else { return false }
        return (nowSecs - latest) >= maxAgeSecs
    }

    /// Calm human-readable freshness text for the `ACCOUNTS` header (e.g. `"synced just now"`, `"synced 24s ago"`, `"syncing…"`).
    public static func formatFreshness(
        accounts: [AccountRecord],
        lastSnapshotAtSecs: UInt64?,
        nowSecs: UInt64,
        isSyncing: Bool
    ) -> String? {
        guard !accounts.isEmpty else { return nil }
        if isSyncing {
            return "syncing…"
        }
        guard let latest = latestSyncTimestamp(accounts: accounts, lastSnapshotAtSecs: lastSnapshotAtSecs) else {
            return "awaiting sync"
        }
        if nowSecs <= latest || (nowSecs - latest) < 15 {
            return "synced just now"
        }
        let elapsed = nowSecs - latest
        if elapsed < 60 {
            return "synced \(elapsed)s ago"
        }
        return "synced \(DurationFormatter.formatRemaining(seconds: elapsed)) ago"
    }
}

/// Orthogonal model size / compute weight schematic (`1` = fast/light, `2` = balanced/standard, `3` = frontier/heavy).
public enum ModelWeight: Int, CaseIterable, Comparable, Equatable, Hashable, Sendable {
    case light = 1
    case standard = 2
    case heavy = 3

    public static func < (lhs: ModelWeight, rhs: ModelWeight) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var filledBars: Int { rawValue }

    public var tierLabel: String {
        switch self {
        case .light: return "Light"
        case .standard: return "Standard"
        case .heavy: return "Heavy"
        }
    }
}

/// Resolved model size and display badge metadata for an active or completed task.
public struct TaskModelDescriptor: Equatable, Hashable, Sendable {
    public let weight: ModelWeight
    public let shortLabel: String
    public let tooltip: String

    public init(weight: ModelWeight, shortLabel: String, tooltip: String) {
        self.weight = weight
        self.shortLabel = shortLabel
        self.tooltip = tooltip
    }
}

/// Uses the session's reported model, requested family, or tier. A prompt can mention any model.
public enum TaskModelResolver {
    // Skip unrelated IDs with String equality, then confirm UTF-8 on every match.
    // A second matching row makes the detail ambiguous regardless of list order.
    // spec[impl sync.compat.released-apps+2]
    private static func only<Row>(_ rows: [Row], where matches: (Row) -> Bool) -> Row? {
        var found: Int?
        for i in rows.indices where matches(rows[i]) {
            guard found == nil else { return nil }
            found = i
        }
        return found.map { rows[$0] }
    }

    private static func sameProvider(_ a: ProviderKind, _ b: ProviderKind) -> Bool {
        a == b && a.rawValue.utf8.elementsEqual(b.rawValue.utf8)
    }

    /// A direct daemon may omit the Mac on a session or its harness. A relay cannot.
    public static func account(for task: TaskRecord, in accounts: [AccountRecord], relay: Bool) -> AccountRecord? {
        guard let id = task.accountId, !id.isEmpty, task.hostId?.isEmpty != true, !relay || task.hostId != nil else { return nil }
        let row = only(accounts) { account in
            guard account.id == id, account.id.utf8.elementsEqual(id.utf8) else { return false }
            let host = account.hostId ?? account.pinnedHost
            if !relay, task.hostId == nil || host == nil || (account.hostId == nil && host == "local") { return true }
            return SessionIdentity.same(host, task.hostId)
        }
        guard let row, sameProvider(row.provider, task.provider) else { return nil }
        return row
    }

    private static func leaseTier(for task: TaskRecord, in leases: [Lease], relay: Bool) -> ModelTier? {
        guard let id = task.sessionId, !id.isEmpty, task.hostId?.isEmpty != true, !relay || task.hostId != nil else { return nil }
        let row = only(leases) { lease in
            lease.sessionId == id && lease.sessionId.utf8.elementsEqual(id.utf8)
                && (task.hostId == nil || SessionIdentity.same(lease.hostId, task.hostId))
        }
        guard let row, sameProvider(row.provider, task.provider),
              task.accountId == nil || SessionIdentity.same(row.accountId, task.accountId) else { return nil }
        return row.tier
    }

    public static func resolve(
        task: TaskRecord,
        leases: [Lease] = [],
        accounts: [AccountRecord] = [],
        relay: Bool = false
    ) -> TaskModelDescriptor {
        let reported = task.model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !reported.isEmpty, let model = parseModelString(reported, provider: task.provider) {
            return model
        }
        let tier = task.tier ?? leaseTier(for: task, in: leases, relay: relay)
        if reported.isEmpty, let request = requestedModel(for: task, tier: tier) {
            return request
        }
        if let tier {
            return descriptor(for: tier, provider: task.provider)
        }
        if let row = account(for: task, in: accounts, relay: relay), row.activeFrontierSessions > 0 {
            return descriptor(for: .frontier, provider: task.provider)
        }

        switch task.provider {
        case .antigravity:
            return TaskModelDescriptor(
                weight: .light,
                shortLabel: "Hydrogen",
                tooltip: "Light model · Hydrogen (\(task.provider.displayName))"
            )
        case .claude, .codex, .unknown:
            return TaskModelDescriptor(
                weight: .standard,
                shortLabel: "Standard",
                tooltip: "Standard model · \(task.provider.displayName)"
            )
        }
    }

    public static func parseModelString(_ raw: String, provider: ProviderKind) -> TaskModelDescriptor? {
        let lower = raw.lowercased()
        if lower.contains("o4-mini") {
            return TaskModelDescriptor(
                weight: .light,
                shortLabel: "o4-mini",
                tooltip: "Light model · o4-mini (\(raw))"
            )
        }
        if lower.contains("gpt-5") {
            return TaskModelDescriptor(
                weight: .standard,
                shortLabel: "GPT-5",
                tooltip: "Standard model · GPT-5 (\(raw))"
            )
        }

        let tokens = Set(
            lower.components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }
        )
        let candidates: [(token: String, weight: ModelWeight, label: String)] = [
            ("fable", .heavy, "Fable"),
            ("opus", .heavy, "Opus"),
            ("sonnet", .standard, "Sonnet"),
            ("haiku", .light, "Haiku"),
            ("astra", .heavy, "Astra"),
            ("o3", .heavy, "o3"),
            ("o1", .heavy, "o1"),
            ("mini", .light, "Mini"),
            ("nano", .light, "Nano"),
            ("sol", .standard, "Sol"),
            ("terra", .standard, "Terra"),
            ("luna", .light, "Luna"),
            ("ultra", .heavy, "Ultra"),
            ("pro", .heavy, "Pro"),
            ("flash", .light, "Flash"),
            ("hydrogen", .light, "Hydrogen"),
            ("codex", .standard, "Codex"),
            ("frontier", .heavy, "Frontier"),
            ("standard", .standard, "Standard"),
        ]

        for entry in candidates where tokens.contains(entry.token) {
            return TaskModelDescriptor(
                weight: entry.weight,
                shortLabel: entry.label,
                tooltip: "\(entry.weight.tierLabel) model · \(entry.label) (\(raw))"
            )
        }
        return nil
    }

    private static func descriptor(for tier: ModelTier, provider: ProviderKind) -> TaskModelDescriptor {
        switch tier {
        case .frontier:
            return TaskModelDescriptor(
                weight: .heavy,
                shortLabel: "Frontier",
                tooltip: "Heavy frontier tier · \(provider.displayName)"
            )
        case .standard:
            return TaskModelDescriptor(
                weight: .standard,
                shortLabel: "Standard",
                tooltip: "Standard balanced tier · \(provider.displayName)"
            )
        case .hydrogen:
            return TaskModelDescriptor(
                weight: .light,
                shortLabel: "Hydrogen",
                tooltip: "Fast lightweight tier · \(provider.displayName)"
            )
        case .unknown(let name):
            if let parsed = parseModelString(name, provider: provider) {
                return parsed
            }
            return TaskModelDescriptor(
                weight: .standard,
                shortLabel: name.capitalized,
                tooltip: "\(name.capitalized) · \(provider.displayName)"
            )
        }
    }

    // The host records the requested order before the wrapper starts. A tier can admit
    // several families, and a receipt can arrive after the session changes providers.
    // spec[ref ui.model.families]
    private static func requestedModel(for task: TaskRecord, tier: ModelTier?) -> TaskModelDescriptor? {
        guard (task.origin ?? .dispatch) == .dispatch,
              let route = task.facets["vapor.routing"],
              let work = route["work_class"]?.stringValue, MissionWork(rawValue: work) != nil,
              let name = route["choice"]?.stringValue, let family = SessionModelChoice(rawValue: name),
              family.provider == task.provider, route["family_order"] == .array([.string(name)]) else { return nil }

        let expected: (tier: ModelTier, weight: ModelWeight)
        switch SessionModelChoice.roots.first(where: { $0.children.contains(family) }) {
        case .frontier: expected = (.frontier, .heavy)
        case .standard: expected = (.standard, .standard)
        case .light: expected = (.hydrogen, .light)
        default: return nil
        }
        guard tier == nil || tier == expected.tier else { return nil }
        let label = "Requested \(family.label)"
        return TaskModelDescriptor(weight: expected.weight, shortLabel: label, tooltip: "\(label) · \(task.provider.displayName)")
    }
}

/// Pure helpers for headless, terminal-free provider CLI sign-in.
public enum HarnessLoginOutput {
    private static let allowedAuthHosts: [String] = [
        "claude.ai",
        "claude.com",
        "auth.openai.com",
        "chatgpt.com",
        "accounts.google.com",
    ]

    /// True when `url` is an HTTPS sign-in link on a recognized provider auth host.
    public static func isAllowedAuthURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.user == nil,
              url.password == nil,
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return false
        }
        return allowedAuthHosts.contains { allowed in
            host == allowed || host.hasSuffix("." + allowed)
        }
    }

    /// Extracts the first recognized provider OAuth URL from a line of CLI output.
    public static func extractAuthURL(from text: String) -> URL? {
        let stripped = stripANSI(text)
        var searchStart = stripped.startIndex
        while let range = stripped.range(of: "https://", range: searchStart..<stripped.endIndex) {
            var end = range.upperBound
            while end < stripped.endIndex {
                let ch = stripped[end]
                if ch.isWhitespace || ch == "\"" || ch == "'" || ch == "<" || ch == ">" {
                    break
                }
                end = stripped.index(after: end)
            }
            var candidate = String(stripped[range.lowerBound..<end])
            while let last = candidate.last, ".,);]".contains(last) {
                candidate.removeLast()
            }
            if let url = URL(string: candidate), isAllowedAuthURL(url) {
                return url
            }
            searchStart = end
        }
        return nil
    }

    /// Strips ANSI codes and URL query parameters (which carry OAuth state/PKCE) from
    /// CLI output before showing an error to the user or recording a flight event.
    public static func sanitizeErrorMessage(_ raw: String, provider: ProviderKind) -> String {
        let cleaned = stripANSI(raw)
        let lines = cleaned
            .components(separatedBy: .newlines)
            .map { redactURLQueries($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else {
            return "\(provider.displayName) sign-in exited before completing. Check that the CLI is installed and try again."
        }
        // Prefer an explicit error line over boilerplate instructions.
        if let explicit = lines.last(where: { line in
            let lower = line.lowercased()
            return lower.contains("error")
                || lower.contains("not found")
                || lower.contains("already exists")
                || lower.contains("failed")
                || lower.contains("denied")
                || lower.contains("address already in use")
        }) {
            return explicit
        }
        return lines.last ?? "\(provider.displayName) sign-in failed."
    }

    /// Returns the shell command run by `HarnessLoginRunner` without opening Terminal.app.
    public static func shellCommand(for provider: ProviderKind, plan: ProfileLoginPlan?) -> String? {
        switch provider {
        case .claude, .codex:
            return plan?.terminalCommand
        case .antigravity:
            return "agy login && agy login --status >/dev/null 2>&1"
        case .unknown:
            return nil
        }
    }

    private static func stripANSI(_ text: String) -> String {
        let withoutOSC = text.replacingOccurrences(
            of: "\u{001B}\\][^\u{0007}\u{001B}]*(?:\u{0007}|\u{001B}\\\\)",
            with: "",
            options: .regularExpression
        )
        return withoutOSC.replacingOccurrences(
            of: "\u{001B}\\[[0-9;?]*[ -/]*[@-~]",
            with: "",
            options: .regularExpression
        )
    }

    private static func redactURLQueries(_ line: String) -> String {
        line.replacingOccurrences(
            of: #"https?://[^\s"'<>]+"#,
            with: "[sign-in link]",
            options: .regularExpression
        )
    }
}
