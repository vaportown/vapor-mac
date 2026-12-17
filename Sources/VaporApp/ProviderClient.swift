// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporMacCore

/// Only these three local commands can be installed. A new provider from a host
/// snapshot cannot supply a download URL, executable name, or signing identity.
enum ProviderClient: String, CaseIterable, Sendable {
    case claude, codex, agy

    init?(_ provider: ProviderKind) {
        switch provider {
        case .claude: self = .claude
        case .codex: self = .codex
        case .antigravity: self = .agy
        case .unknown: return nil
        }
    }

    var provider: ProviderKind {
        switch self {
        case .claude: .claude
        case .codex: .codex
        case .agy: .antigravity
        }
    }

    var name: String { self == .claude ? "Claude Code" : provider.displayName }

    var publisher: String {
        switch self {
        case .claude: "Anthropic"
        case .codex: "OpenAI"
        case .agy: "Google"
        }
    }

    var instructions: URL {
        switch self {
        case .claude: URL(string: "https://code.claude.com/docs/en/setup")!
        case .codex: URL(string: "https://developers.openai.com/codex/cli/")!
        case .agy: URL(string: "https://antigravity.google/docs/getting-started/?tab=cli")!
        }
    }

    var codeRequirement: String {
        let (identifier, team) = switch self {
        case .claude: ("com.anthropic.claude-code", "Q6L2SF6YDW")
        case .codex: ("codex", "2DC432GLL2")
        case .agy: ("cli", "EQHXZ8M8AV")
        }
        return #"anchor apple generic and identifier "\#(identifier)" and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "\#(team)""#
    }

    struct Release: Equatable, Sendable {
        let url: URL
        let digest: String
        let bytes: Int64?
        /// Only this file is streamed out of the archive. Claude ships a bare executable.
        let member: String?
    }

    // Use the vendors' public release feeds. Never execute a downloaded installer
    // script or edit a person's shell profile to make the service find a client.
    func release(arm64: Bool, read: (URL) async throws -> Data) async throws -> Release {
        func version(_ value: String) throws -> String {
            let parts = value.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 3, parts.allSatisfy({ UInt32($0) != nil && $0.allSatisfy(\.isNumber) })
            else { throw ClientInstallError.release }
            return value
        }
        func digest(_ value: String) throws -> String {
            guard value.utf8.count == (self == .agy ? 128 : 64), value.allSatisfy(\.isHexDigit)
            else { throw ClientInstallError.release }
            return value.lowercased()
        }

        let decoder = JSONDecoder()
        switch self {
        case .claude:
            struct Manifest: Decodable {
                struct Platform: Decodable {
                    let binary: String
                    let size: Int64
                    let checksum: String
                }
                let version: String
                let platforms: [String: Platform]
            }
            let base = URL(string: "https://downloads.claude.ai/claude-code-releases")!
            let value = try await read(base.appendingPathComponent("latest"))
            let number = try version(String(decoding: value, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
            let root = base.appendingPathComponent(number)
            let manifest = try decoder.decode(Manifest.self, from: await read(root.appendingPathComponent("manifest.json")))
            let key = arm64 ? "darwin-arm64" : "darwin-x64"
            guard manifest.version == number, let file = manifest.platforms[key], file.binary == rawValue,
                  (1...ClientInstaller.maxBytes).contains(file.size) else { throw ClientInstallError.release }
            return try Release(url: root.appendingPathComponent(key).appendingPathComponent(rawValue),
                               digest: digest(file.checksum), bytes: file.size, member: nil)
        case .codex:
            struct Channel: Decodable {
                struct Asset: Decodable {
                    let name: String
                    let digest: String?
                    let browser_download_url: URL
                }
                let tag_name: String
                let assets: [Asset]
            }
            let base = URL(string: "https://releases.openai.com/codex")!
            let channel = try decoder.decode(Channel.self, from: await read(base.appendingPathComponent("channels/latest")))
            let member = "codex-\(arm64 ? "aarch64" : "x86_64")-apple-darwin"
            let filename = "\(member).tar.gz"
            guard channel.tag_name.hasPrefix("rust-v"),
                  let asset = channel.assets.first(where: { $0.name == filename }),
                  let checksum = asset.digest, checksum.hasPrefix("sha256:") else { throw ClientInstallError.release }
            let number = try version(String(channel.tag_name.dropFirst(6)))
            let url = base.appendingPathComponent("releases/\(number)/\(filename)")
            guard asset.browser_download_url == url else { throw ClientInstallError.release }
            return try Release(url: url, digest: digest(String(checksum.dropFirst(7))), bytes: nil, member: member)
        case .agy:
            struct Manifest: Decodable {
                let version: String
                let url: URL
                let sha512: String
            }
            let base = URL(string: "https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests")!
            let data = try await read(base.appendingPathComponent(arm64 ? "darwin_arm64.json" : "darwin_amd64.json"))
            let manifest = try decoder.decode(Manifest.self, from: data)
            let number = try version(manifest.version)
            let prefix = "https://storage.googleapis.com/antigravity-public/antigravity-cli/\(number)-"
            let suffix = arm64 ? "/darwin-arm/cli_mac_arm64.tar.gz" : "/darwin-x64/cli_mac_x64.tar.gz"
            let link = manifest.url.absoluteString
            guard link.hasPrefix(prefix), link.hasSuffix(suffix),
                  UInt64(link.dropFirst(prefix.count).dropLast(suffix.count)) != nil
            else { throw ClientInstallError.release }
            return try Release(url: manifest.url, digest: digest(manifest.sha512), bytes: nil, member: "antigravity")
        }
    }
}

enum ClientInstallError: Error, Equatable, Sendable {
    case release, verification, storage, conflict, connection

    func message(for client: ProviderClient) -> String {
        switch self {
        case .release:
            "Couldn’t find a Mac download from \(client.publisher). Try again or use the installation guide."
        case .verification:
            "Vapor couldn’t verify the download from \(client.publisher). Nothing was installed."
        case .storage:
            "Check free space and write access to ~/.local/bin, then try again."
        case .conflict:
            "An item already uses ~/.local/bin/\(client.rawValue). Check it before installing."
        case .connection:
            "The download stopped. Check your connection and try again."
        }
    }
}
