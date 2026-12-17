// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CryptoKit
import Foundation
import VaporMacCore
import XCTest
@testable import VaporApp

/// Synthetic release feeds and files. No test launches or downloads a provider.
final class ClientInstallerTests: XCTestCase {
    private let sha256 = String(repeating: "ab", count: 32)
    private let sha512 = String(repeating: "cd", count: 64)

    private func temporaryHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: home) }
        return home
    }

    func testStatusCheckRejectsUnsignedCommandsAndRunsOnlyTheStatusSubcommand() async throws {
        let home = try temporaryHome()
        let agy = home.appendingPathComponent("agy")
        let marker = home.appendingPathComponent("agy.ran")
        try """
        #!/bin/sh
        touch "$0.ran"
        test "$#" = 2 && test "$1" = login && test "$2" = --status &&
        test "$AGY_CLI_DISABLE_AUTO_UPDATE" = true && test "$BROWSER" = /usr/bin/false &&
        test "$PWD" = /
        """.write(to: agy, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: agy.path)
        let installer = ClientInstaller(directories: [home.path])
        XCTAssertTrue(installer.installed(.agy))
        let signedIn = await installer.antigravitySignedIn()
        XCTAssertFalse(signedIn)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))

        let process = ClientInstaller.statusProcess(agy, home: home.path)
        XCTAssertEqual(process.environment?.count, 4)
        XCTAssertEqual(process.environment?["HOME"], home.path)
        XCTAssertTrue(SetupCommand.run(process, timeout: 2))
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        let failed = ClientInstaller.statusProcess(agy, home: home.path)
        failed.arguments = ["login"]
        XCTAssertFalse(SetupCommand.run(failed, timeout: 2))
    }

    func testEachVendorHasOneExplicitCommandAndFeedPerMacArchitecture() async throws {
        XCTAssertNil(ProviderClient(.unknown("future")))
        XCTAssertEqual(ProviderClient.allCases.map(\.rawValue), ["claude", "codex", "agy"])
        for client in ProviderClient.allCases {
            XCTAssertEqual(ProviderClient(client.provider), client)
            XCTAssertEqual(client.instructions.scheme, "https")
        }
        for arm in [true, false] {
            let platform = arm ? "darwin-arm64" : "darwin-x64"
            let claude = try await ProviderClient.claude.release(arm64: arm) { url in
                XCTAssertEqual(url.host, "downloads.claude.ai")
                if url.lastPathComponent == "latest" { return Data("2.1.4\n".utf8) }
                XCTAssertEqual(url.path, "/claude-code-releases/2.1.4/manifest.json")
                return Data("""
                    {"version":"2.1.4","platforms":{"\(platform)":{"binary":"claude","size":1234,"checksum":"\(sha256)"}}}
                    """.utf8)
            }
            XCTAssertEqual(claude.url.path, "/claude-code-releases/2.1.4/\(platform)/claude")
            XCTAssertEqual(claude.bytes, 1234)
            XCTAssertEqual(claude.digest, sha256)
            XCTAssertNil(claude.member)

            let member = arm ? "codex-aarch64-apple-darwin" : "codex-x86_64-apple-darwin"
            let codexURL = "https://releases.openai.com/codex/releases/1.2.3/\(member).tar.gz"
            let codex = try await ProviderClient.codex.release(arm64: arm) { url in
                XCTAssertEqual(url.absoluteString, "https://releases.openai.com/codex/channels/latest")
                return Data("""
                    {"tag_name":"rust-v1.2.3","assets":[{"name":"\(member).tar.gz","browser_download_url":"\(codexURL)","digest":"sha256:\(sha256)"}]}
                    """.utf8)
            }
            XCTAssertEqual(codex.url.absoluteString, codexURL)
            XCTAssertEqual(codex.member, member)
            XCTAssertEqual(codex.digest, sha256)

            let suffix = arm ? "darwin-arm/cli_mac_arm64.tar.gz" : "darwin-x64/cli_mac_x64.tar.gz"
            let agyURL = "https://storage.googleapis.com/antigravity-public/antigravity-cli/1.2.3-12345/\(suffix)"
            let agy = try await ProviderClient.agy.release(arm64: arm) { url in
                XCTAssertEqual(url.lastPathComponent, arm ? "darwin_arm64.json" : "darwin_amd64.json")
                return Data("""
                    {"version":"1.2.3","url":"\(agyURL)","sha512":"\(sha512)"}
                    """.utf8)
            }
            XCTAssertEqual(agy.url.absoluteString, agyURL)
            XCTAssertEqual(agy.digest, sha512)
            XCTAssertEqual(agy.member, "antigravity")
        }
    }

    func testFeedCannotChangeThePublisherMemberVersionOrHashFormat() async throws {
        func reject(_ client: ProviderClient, _ body: String, latest: String = "1.0.0") async {
            do {
                _ = try await client.release(arm64: true) { url in
                    Data((url.lastPathComponent == "latest" && client == .claude ? latest : body).utf8)
                }
                XCTFail("Unexpected release for \(client)")
            } catch {
                XCTAssertEqual(error as? ClientInstallError, .release)
            }
        }
        for bad in ["../../file", "1", "2.1.0/beta", "1..0", "-1.2.3", "1.0.0?x=y"] {
            await reject(.claude, "{}", latest: bad)
        }
        for (name, hash, size, version) in [("../claude", sha256, 12, "1.0.0"), ("claude", sha256, 0, "1.0.0"),
               ("claude", sha256, 1_000_000_000, "1.0.0"), ("claude", sha256, 12, "1.2.3"), ("claude", "bad", 12, "1.0.0")] {
            await reject(.claude, """
                {"version":"\(version)","platforms":{"darwin-arm64":{"binary":"\(name)","size":\(size),"checksum":"\(hash)"}}}
                """)
        }
        let archive = "codex-aarch64-apple-darwin.tar.gz"
        for url in ["https://other.invalid/\(archive)", "https://releases.openai.com/codex/releases/1.0.1/\(archive)"] {
            await reject(.codex, """
                {"tag_name":"rust-v1.0.0","assets":[{"name":"\(archive)","browser_download_url":"\(url)","digest":"sha256:\(sha256)"}]}
                """)
        }
        for extra in ["123?path=", "123/some/path", "456.xml"] {
            await reject(.agy, """
                {"version":"1.0.0","url":"https://storage.googleapis.com/antigravity-public/antigravity-cli/1.0.0-\(extra)/darwin-arm/cli_mac_arm64.tar.gz","sha512":"\(sha512)"}
                """)
        }
    }

    func testOnlyExecutableFilesOnTheServicePathCountAndRepeatInstallIsANoOp() async throws {
        let home = try temporaryHome()
        let homebrew = home.appendingPathComponent("homebrew")
        try FileManager.default.createDirectory(at: homebrew, withIntermediateDirectories: false)
        let installer = ClientInstaller(directories: [home.appendingPathComponent(".local/bin").path, homebrew.path])
        for client in ProviderClient.allCases {
            let command = homebrew.appendingPathComponent(client.rawValue)
            try FileManager.default.createDirectory(at: command, withIntermediateDirectories: false)
            XCTAssertFalse(installer.installed(client))
            try FileManager.default.removeItem(at: command)
            let target = home.appendingPathComponent(client.rawValue + "-test")
            try FileManager.default.createSymbolicLink(at: command, withDestinationURL: target)
            XCTAssertFalse(installer.installed(client))
            try Data("fixture".utf8).write(to: target)
            XCTAssertFalse(installer.installed(client))
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: target.path)
            XCTAssertTrue(installer.installed(client))
            try await installer.install(client) { _ in XCTFail("Already installed") }
            XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".local").path))
        }
    }

    func testInstallRejectsRedirectedOrWritableBinFolderAndConflictingFiles() async throws {
        let home = try temporaryHome()
        let local = home.appendingPathComponent(".local")
        let bin = local.appendingPathComponent("bin")
        let installer = ClientInstaller(directories: [bin.path])
        try FileManager.default.createSymbolicLink(at: local, withDestinationURL: home)
        XCTAssertThrowsError(try installer.installationFolder())
        try FileManager.default.removeItem(at: local)
        _ = try installer.installationFolder()
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: bin.path)
        XCTAssertThrowsError(try installer.installationFolder())
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)
        let path = bin.appendingPathComponent("codex")
        let original = Data("keep".utf8)
        try original.write(to: path)
        do {
            try await installer.install(.codex) { _ in XCTFail("Conflicting file") }
            XCTFail("Overwrote a file")
        } catch {
            XCTAssertEqual(error as? ClientInstallError, .conflict)
        }
        let stage = home.appendingPathComponent("stage")
        try Data("fixture".utf8).write(to: stage)
        let folder = try installer.installationFolder()
        XCTAssertThrowsError(try folder.publish(stage, as: .codex)) {
            XCTAssertEqual($0 as? ClientInstallError, .conflict)
        }
        XCTAssertEqual(try Data(contentsOf: path), original)
        try FileManager.default.removeItem(at: path)
        try FileManager.default.createSymbolicLink(atPath: path.path, withDestinationPath: "missing")
        XCTAssertThrowsError(try folder.publish(stage, as: .codex))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: path.path), "missing")
    }

    func testDownloadCannotPublishThroughAChangedCommandDirectory() throws {
        let home = try temporaryHome()
        let bin = home.appendingPathComponent(".local/bin")
        let installer = ClientInstaller(directories: [bin.path])
        let folder = try installer.installationFolder()
        let stage = try folder.makeStage()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: stage) }
        let executable = stage.appendingPathComponent("codex")
        try Data("fixture".utf8).write(to: executable)
        func rejected() {
            XCTAssertThrowsError(try folder.makeStage())
            XCTAssertThrowsError(try folder.publish(executable, as: .codex)) {
                XCTAssertEqual($0 as? ClientInstallError, .storage)
            }
            XCTAssertFalse(fm.fileExists(atPath: bin.appendingPathComponent("codex").path))
        }
        try fm.setAttributes([.posixPermissions: 0o775], ofItemAtPath: bin.path)
        rejected()
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)
        let original = home.appendingPathComponent("original")
        try fm.moveItem(at: bin, to: original)
        try fm.createSymbolicLink(at: bin, withDestinationURL: home)
        rejected()
        try fm.removeItem(at: bin)
        try fm.createDirectory(at: bin, withIntermediateDirectories: false)
        rejected()
        XCTAssertFalse(fm.fileExists(atPath: original.appendingPathComponent("codex").path))
        let refreshed = try installer.installationFolder()
        try refreshed.publish(executable, as: .codex)
        XCTAssertEqual(try Data(contentsOf: bin.appendingPathComponent("codex")), Data("fixture".utf8))
    }

    func testExactSizeAndDigestAreNecessaryButCannotReplaceVendorSignature() throws {
        let home = try temporaryHome()
        let data = Data("fixture".utf8)
        let file = home.appendingPathComponent("claude")
        try data.write(to: file)
        let installer = ClientInstaller(directories: [])
        for digest in [SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
                       SHA512.hash(data: data).map { String(format: "%02x", $0) }.joined()] {
            let release = ProviderClient.Release(url: file, digest: digest, bytes: Int64(data.count), member: nil)
            try installer.verifyDownload(file, release: release)
            XCTAssertThrowsError(try installer.verifyDownload(file, release: .init(url: file, digest: digest, bytes: 1, member: nil)))
        }
        XCTAssertThrowsError(try installer.verifyDownload(file, release: .init(url: file, digest: sha256, bytes: nil, member: nil)))
        for client in ProviderClient.allCases {
            for url in [file, URL(fileURLWithPath: "/usr/bin/true")] {
                XCTAssertThrowsError(try installer.verifySignature(url, client: client)) {
                    XCTAssertEqual($0 as? ClientInstallError, .verification)
                }
            }
        }
    }

    func testExtractionStreamsOnlyTheNamedFileAndCannotClobberAnotherPath() throws {
        let home = try temporaryHome()
        let data = Data("signed in production".utf8)
        let payload = home.appendingPathComponent("payload")
        try data.write(to: payload)
        let other = home.appendingPathComponent("other")
        try Data("ignore".utf8).write(to: other)
        let archive = home.appendingPathComponent("client.tar.gz")
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-czf", archive.path, "-C", home.path, "other", "payload"]
        tar.environment = ["PATH": "/usr/bin:/bin"]
        try tar.run()
        tar.waitUntilExit()
        XCTAssertEqual(tar.terminationStatus, 0)
        try FileManager.default.removeItem(at: other)
        let installer = ClientInstaller(directories: [])
        let command = home.appendingPathComponent("command")
        try installer.unpack("payload", from: archive, to: command)
        XCTAssertEqual(try Data(contentsOf: command), data)
        XCTAssertFalse(FileManager.default.fileExists(atPath: other.path))
        XCTAssertThrowsError(try installer.unpack("other", from: archive, to: command))
        XCTAssertThrowsError(try installer.unpack("missing", from: archive, to: other))
        XCTAssertEqual(try Data(contentsOf: command), data)
    }
}
