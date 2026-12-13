// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class AccountOnboardingTests: XCTestCase {
    func testInventoryCountsSeatsAndExplainsUnavailablePlacementWithoutDisplayingIds() throws {
        let data = Data(#"{"imported":[],"skipped":[],"inventory":[{"provider":"codex","source":"managed","status":"existing","account_id":"private-id"},{"provider":"codex","source":"managed","status":"unavailable","reason":"other_machine","account_id":"private-other"},{"provider":"codex","source":"local","status":"alias","reason":"duplicate"},{"provider":"antigravity","source":"local","status":"imported"}]}"#.utf8)
        let result = try JSONDecoder().decode(ImportAccountsResponse.self, from: data)
        XCTAssertEqual(result.inventory?.count, 4)
        XCTAssertTrue(result.summary.contains("1 added"))
        XCTAssertTrue(result.summary.contains("1 duplicate"))
        XCTAssertTrue(result.recoveryNotes.joined().contains("assigned Mac"))
        XCTAssertFalse((result.summary + result.recoveryNotes.joined()).contains("private"))
        let old = try JSONDecoder().decode(ImportAccountsResponse.self, from: Data(#"{"imported":[],"skipped":[]}"#.utf8))
        XCTAssertNil(old.inventory)
        let unresolved = AccountRecord(id: "codex:fixture", label: "Work", provider: .codex,
                                       readiness: .limited(resetsAtSecs: nil, reason: "Local seat identity unavailable"))
        XCTAssertEqual(AccountAvailability.recovery(for: unresolved, now: 10),
                       AccountAvailability.guidance(for: "identity_unverified"))
    }

    func testTargetedQualificationCanFindAnExistingCanonicalSeat() throws {
        func receipt(_ rows: String, skipped: String = "[]") throws -> ImportAccountsResponse {
            try JSONDecoder().decode(ImportAccountsResponse.self, from: Data("{\"imported\":[],\"skipped\":\(skipped),\"inventory\":\(rows)}".utf8))
        }
        let original = try receipt(#"[{"provider":"codex","source":"local","account_id":"canonical","status":"existing"},{"provider":"codex","source":"managed","account_id":"target","status":"unavailable","reason":"qualification_expired"}]"#)
        XCTAssertTrue(original.recoveryNotes.contains("Codex · Choose Verify harness next to the work login on its assigned Mac."))
        let alias = try receipt(#"[{"provider":"codex","source":"managed","account_id":"canonical","status":"alias","reason":"duplicate"}]"#, skipped: #"["target"]"#)
        let merged = original.replacingReceipt(for: "target", with: alias)
        XCTAssertEqual(merged.inventory?.map(\.status), ["existing", "alias"])
        XCTAssertEqual(merged.replacingReceipt(for: "target", with: alias), merged)
        XCTAssertEqual(original.replacingReceipt(for: "different", with: alias), original)
    }

    func testIsolatedSignInHonorsTheSourceSpecificImportReceipt() throws {
        let raw = #"{"imported":[],"skipped":[],"inventory":[{"provider":"codex","source":"vapor_profile","account_id":"blocked","status":"unavailable","reason":"signed_out"},{"provider":"codex","source":"vapor_profile","account_id":"canonical","status":"alias","reason":"duplicate"},{"provider":"codex","source":"vapor_profile","account_id":"ready","status":"existing"}]}"#
        let receipt = try JSONDecoder().decode(ImportAccountsResponse.self, from: Data(raw.utf8))
        XCTAssertTrue(receipt.profileRegistrationIssue(provider: .codex, accountId: "blocked")?.contains("Sign in") == true)
        XCTAssertTrue(receipt.profileRegistrationIssue(provider: .codex, accountId: "other")?.contains("duplicate") == true)
        XCTAssertNil(receipt.profileRegistrationIssue(provider: .codex, accountId: "ready"))
        XCTAssertFalse(receipt.profileRegistrationIssue(provider: .claude, accountId: "other")?.contains("duplicate") == true)
    }

    func testOnlyCanonicalFreshAntigravityMeterGetsItsLocalNativeIdentity() throws {
        let raw = #"{"accounts":[{"id":"antigravity:local","provider":"antigravity","label":"Antigravity (local)","readiness":"ready","supports_images":false,"active_sessions":0,"active_frontier_sessions":0,"usage":{"observed_at_secs":100,"groups":[],"earned_reset_available":false},"facets":{"vapor-native-login":{"email":"fixture@example.test","plan":"Google AI Ultra","observed_at_secs":96}}}]}"#
        let projection = try JSONDecoder().decode(TrailRunways.self, from: Data(raw.utf8))
        let meter = UsageSnapshot(observedAtSecs: 100)
        let account = AccountRecord(id: "antigravity:local", label: "Antigravity (local)", provider: .antigravity,
                                    readiness: .ready, usage: meter)
        XCTAssertTrue(TrailRunways.meters(in: [account]).count == 1)
        XCTAssertEqual(projection.nativeLogin(for: account, at: 101)?.plan, "Google AI Ultra")
        XCTAssertNil(projection.nativeLogin(for: account, at: 1_001))
        var other = account
        other.hostId = "other-host"
        XCTAssertNil(projection.nativeLogin(for: other, at: 101))
        other = account
        other.usage = UsageSnapshot(observedAtSecs: 105)
        XCTAssertEqual(projection.nativeLogin(for: other, at: 106)?.email, "fixture@example.test")
        other.usage = nil
        XCTAssertEqual(projection.nativeLogin(for: other, at: 106)?.email, "fixture@example.test")
        XCTAssertEqual(TrailRunways.meters(in: [other]).count, 1)
    }

    func testDeclaredManagedLabelIsScopedAndPreservesCustomNames() throws {
        let id = "codex:managed:" + String(repeating: "a", count: 64)
        let raw = #"{"accounts":[{"id":"ID","provider":"codex","label":"fixture@example.test","readiness":"ready","supports_images":false,"active_sessions":0,"active_frontier_sessions":0,"facets":{"vapor-managed-display":{"label":"fixture@example.test","observed_at_secs":90}}}]}"#.replacingOccurrences(of: "ID", with: id)
        let projection = try JSONDecoder().decode(TrailRunways.self, from: Data(raw.utf8))
        var row = AccountRecord(id: id, label: "Codex work aaaaaaaa", provider: .codex, readiness: .ready)
        XCTAssertEqual(projection.managedLabel(for: row, at: 100), "fixture@example.test")
        XCTAssertNil(projection.nativeLogin(for: row, at: 100))
        XCTAssertNil(projection.managedLabel(for: row, at: 995))
        row.hostId = "another-host"
        XCTAssertNil(projection.managedLabel(for: row, at: 100))
        let renamed = AccountRecord(id: id, label: "My preferred label", provider: .codex, readiness: .ready)
        XCTAssertNil(projection.managedLabel(for: renamed, at: 100))
    }

    func testExhaustionUsesCurrentOrdinaryProviderMetersAndInstallerNeverRestartsActiveService() {
        let exhausted = UsageSnapshot(observedAtSecs: 100, weekly: QuotaWindow(used: 10_000, resetsAtSecs: 4_000, windowSecs: 604_800))
        func seat(_ provider: ProviderKind) -> AccountRecord {
            AccountRecord(id: "seat", label: "Fixture", provider: provider, readiness: .ready, usage: exhausted)
        }
        XCTAssertTrue(AccountAvailability.ordinaryQuotaExhausted(seat(.claude), now: 101))
        XCTAssertFalse(AccountAvailability.ordinaryQuotaExhausted(seat(.claude), now: 1_100))
        XCTAssertFalse(AccountAvailability.ordinaryQuotaExhausted(seat(.antigravity), now: 101))
        XCTAssertTrue(LocalDaemonDiscovery.needsAccountDiscoveryUpdate("0.6.4"))
        XCTAssertTrue(LocalDaemonDiscovery.needsAccountDiscoveryUpdate("0.6.5"))
        XCTAssertTrue(LocalDaemonDiscovery.needsAccountDiscoveryUpdate("0.6.6"))
        XCTAssertTrue(LocalDaemonDiscovery.needsAccountDiscoveryUpdate("0.6.7-beta.1"))
        XCTAssertTrue(LocalDaemonDiscovery.needsAccountDiscoveryUpdate("0.6.7"))
        XCTAssertTrue(LocalDaemonDiscovery.needsAccountDiscoveryUpdate("0.6.12"))
        XCTAssertTrue(LocalDaemonDiscovery.needsAccountDiscoveryUpdate("0.7.0-beta.1"))
        XCTAssertTrue(LocalDaemonDiscovery.needsAccountDiscoveryUpdate("0.7.0"))
        XCTAssertTrue(LocalDaemonDiscovery.needsAccountDiscoveryUpdate("0.7.1"))
        XCTAssertTrue(LocalDaemonDiscovery.needsAccountDiscoveryUpdate("0.7.2-beta.1"))
        XCTAssertTrue(LocalDaemonDiscovery.needsAccountDiscoveryUpdate("0.7.3-rc.1"))
        XCTAssertTrue(LocalDaemonDiscovery.needsAccountDiscoveryUpdate("0.7.4-rc.1"))
        XCTAssertTrue(LocalDaemonDiscovery.needsAccountDiscoveryUpdate("0.7.5-rc.1"))
        for version in ["0.8.0-beta.1+test", "0.7.02", "0.7.2+..", "9007199254740992.0.0"] {
            XCTAssertFalse(LocalDaemonDiscovery.needsAccountDiscoveryUpdate(version), version)
            XCTAssertTrue(LocalDaemonDiscovery.updateMessage(for: version)?.contains("directly on this host") == true, version)
        }
        for version in ["0.7.2", "0.7.2+build.1", "0.7.3", "0.7.4", "0.7.5", "0.7.6", "0.7.7-rc.1"] {
            XCTAssertTrue(LocalDaemonDiscovery.needsAccountDiscoveryUpdate(version), version)
            XCTAssertTrue(LocalDaemonDiscovery.updateMessage(for: version)?.contains("dispatch") == true, version)
        }
        for version in ["0.7.7", "0.7.7+build.1", "0.7.8-rc.1"] {
            XCTAssertTrue(LocalDaemonDiscovery.needsAccountDiscoveryUpdate(version), version)
            XCTAssertTrue(LocalDaemonDiscovery.updateMessage(for: version)?.contains("while this Mac is busy") == true, version)
        }
        for version in ["0.7.8", "0.7.8+build.1", "0.7.10", "0.7.12", "0.7.14-rc.1"] {
            XCTAssertTrue(LocalDaemonDiscovery.needsAccountDiscoveryUpdate(version), version)
            XCTAssertTrue(LocalDaemonDiscovery.updateMessage(for: version)?.contains("session chapters") == true, version)
        }
        for version in ["0.7.14", "0.7.14+build.1", "0.7.17", "0.7.18-rc.1"] {
            XCTAssertTrue(LocalDaemonDiscovery.needsAccountDiscoveryUpdate(version), version)
            XCTAssertTrue(LocalDaemonDiscovery.updateMessage(for: version)?.contains("turn finishes") == true, version)
        }
        for version in ["0.7.18", "0.7.18+build.1", "0.7.19", "0.7.20-rc.1"] {
            XCTAssertTrue(LocalDaemonDiscovery.needsAccountDiscoveryUpdate(version), version)
            XCTAssertTrue(LocalDaemonDiscovery.updateMessage(for: version)?.contains("passages saved from a session") == true, version)
        }
        for version in ["0.7.20", "0.7.20+build.1", "0.7.21-rc.1"] {
            XCTAssertTrue(LocalDaemonDiscovery.needsAccountDiscoveryUpdate(version), version)
            XCTAssertTrue(LocalDaemonDiscovery.updateMessage(for: version)?.contains("reviewed Sessions views") == true, version)
        }
        for version in ["0.7.21", "0.7.21+build.1", "0.7.22-rc.1"] {
            XCTAssertTrue(LocalDaemonDiscovery.needsAccountDiscoveryUpdate(version), version)
            XCTAssertTrue(LocalDaemonDiscovery.updateMessage(for: version)?.contains("local system readings") == true, version)
        }
        for version in ["0.7.22", "0.7.22+build.1", "0.7.23", "0.7.24-rc.1"] {
            XCTAssertTrue(LocalDaemonDiscovery.needsAccountDiscoveryUpdate(version), version)
            XCTAssertTrue(LocalDaemonDiscovery.updateMessage(for: version)?.contains("attachments from a paired iPhone") == true, version)
        }
        for version in ["0.7.24", "0.7.24+build.1", "0.7.25-rc.1", "0.7.25-local.1.gabcdef"] {
            XCTAssertTrue(LocalDaemonDiscovery.needsAccountDiscoveryUpdate(version), version)
            let advice = LocalDaemonDiscovery.updateMessage(for: version)
            XCTAssertTrue(advice?.contains("recover a session after choosing its provider") == true, version)
            XCTAssertTrue(advice?.contains("Finish active sessions and jobs") == true, version)
        }
        for version in ["0.7.25", "0.7.25+build.1", "0.7.26-rc.1", "0.7.26-local.1.gabcdef"] {
            XCTAssertTrue(LocalDaemonDiscovery.needsAccountDiscoveryUpdate(version), version)
            let advice = LocalDaemonDiscovery.updateMessage(for: version)
            XCTAssertTrue(advice?.contains("match Codex usage notices to the right harness") == true, version)
            XCTAssertTrue(advice?.contains("Finish active sessions and jobs") == true, version)
        }
        for version in ["0.7.26", "0.7.26+build.1", "0.7.27-rc.1", "0.7.27-local.1.gabcdef"] {
            XCTAssertTrue(LocalDaemonDiscovery.needsAccountDiscoveryUpdate(version), version)
            let advice = LocalDaemonDiscovery.updateMessage(for: version)
            XCTAssertTrue(advice?.contains("count approvals under the mode in use") == true, version)
            XCTAssertTrue(advice?.contains("Finish active sessions and jobs") == true, version)
        }
        for version in ["0.7.27", "0.7.27+build.1", "0.7.28-rc.1", "0.7.28-local.1.gabcdef"] {
            XCTAssertTrue(LocalDaemonDiscovery.needsAccountDiscoveryUpdate(version), version)
            let advice = LocalDaemonDiscovery.updateMessage(for: version)
            XCTAssertTrue(advice?.contains("use Apps in the terminal") == true, version)
            XCTAssertTrue(advice?.contains("Finish active sessions and jobs") == true, version)
        }
        for version in ["0.7.28", "0.7.28+build.1", "0.7.29"] {
            XCTAssertFalse(LocalDaemonDiscovery.needsAccountDiscoveryUpdate(version), version)
            XCTAssertNil(LocalDaemonDiscovery.updateMessage(for: version), version)
        }
        XCTAssertEqual(LocalDaemonDiscovery.supportsAccountDiscovery("0.6.6"), true)
        XCTAssertTrue(LocalDaemonDiscovery.updateMessage(for: "0.6.7")?.contains("run Missions on this host") == true)
        XCTAssertTrue(LocalDaemonDiscovery.updateMessage(for: "0.7.0")?.contains("view shared fuel from a paired device") == true)
        XCTAssertNil(LocalDaemonDiscovery.updateMessage(for: nil))
        let script = LocalDaemonDiscovery.installScript()
        XCTAssertTrue(script.contains("--start-new-host"))
        XCTAssertFalse(script.contains("daemon restart"))
    }
    func testInstallerUsesItsBundledGuardAndPinsTheHostInBothLaunchModes() throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent("Vapor's bundle " + UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        let helper = directory.appendingPathComponent("install-vapor.sh")
        try Data(#"printf '%s\n' "$@" "#.utf8).write(to: helper)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-ec", LocalDaemonDiscovery.hostInstallCommand(resourceDirectory: directory)]
        let output = Pipe()
        process.standardOutput = output
        XCTAssertEqual(try runToExit(process), 0)
        XCTAssertEqual(String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                       "--host-only\n--vapor-version\nv0.7.28\n")
        let fallback = LocalDaemonDiscovery.hostInstallCommand(resourceDirectory: nil)
        XCTAssertTrue(fallback.contains("vapor-mac/v\(VaporMacVersion.current)/scripts/install.sh"))
        XCTAssertTrue(fallback.contains("--host-only --vapor-version v0.7.28"))
        let update = LocalDaemonDiscovery.installScript(updating: true)
        XCTAssertTrue(update.contains(LocalDaemonDiscovery.installCommand))
        XCTAssertTrue(update.contains("After stopping the local host"))
        XCTAssertFalse(update.contains("daemon install"))
    }

    func testLoginRejectsExistingAndSymlinkedHomesAndRequiresItsOwnVerifiedReceipt() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let bin = root.appendingPathComponent("bin")
        let external = root.appendingPathComponent("external")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        try fm.createDirectory(at: external, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let native = bin.appendingPathComponent("claude")
        try Data("#!/bin/sh\n[ \"$1\" = auth ] && [ \"$2\" = login -o \"$2\" = status ] || exit 9\n[ -z \"$DENY_LOGIN\" ]\n".utf8).write(to: native)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: native.path)
        func run(_ plan: ProfileLoginPlan, deny: Bool = false) throws -> Int32 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", plan.terminalCommand]
            process.environment = ["PATH": bin.path + ":/usr/bin:/bin", "DENY_LOGIN": deny ? "1" : ""]
            process.standardError = FileHandle.nullDevice
            return try runToExit(process)
        }
        func plan(_ home: URL) throws -> ProfileLoginPlan {
            try ProfileLoginPlan.build(provider: .claude, label: "work", homeDirectory: home.path)
        }
        let home = root.appendingPathComponent("home")
        let parent = home.appendingPathComponent(".config/vapor/profiles/claude")
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let first = try plan(home)
        XCTAssertNotEqual(try run(first, deny: true), 0)
        XCTAssertFalse(first.hasCompletedLogin)
        XCTAssertEqual(try run(first), 0)
        XCTAssertTrue(first.hasCompletedLogin)
        let another = try plan(home)
        XCTAssertFalse(another.hasCompletedLogin)
        XCTAssertNotEqual(try run(another), 0)
        try fm.removeItem(atPath: first.profileDir)
        try fm.createSymbolicLink(atPath: first.profileDir, withDestinationPath: external.path)
        XCTAssertNotEqual(try run(first), 0)
        XCTAssertFalse(first.hasCompletedLogin)
        let secondHome = root.appendingPathComponent("second-home")
        try fm.createDirectory(at: secondHome, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: secondHome.appendingPathComponent(".config"), withDestinationURL: external)
        XCTAssertNotEqual(try run(plan(secondHome)), 0)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: external.path), [])
    }

    func testExistingProfileSlugsAvoidsLeftoverDirectoriesOnDisk() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let codexDir = home.appendingPathComponent(".config/vapor/profiles/codex")
        try fm.createDirectory(at: codexDir.appendingPathComponent("codex-5"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: home) }

        let onDisk = ProfileLoginPlan.existingProfileSlugs(provider: .codex, homeDirectory: home.path)
        XCTAssertTrue(onDisk.contains("codex-5"))

        let plan = try ProfileLoginPlan.build(
            provider: .codex,
            label: "codex-5",
            homeDirectory: home.path,
            existingIds: onDisk
        )
        XCTAssertEqual(plan.slug, "codex-5-2")
        XCTAssertEqual(plan.accountId, "codex:codex-5-2")
    }

    func testHarnessLoginOutputExtractsAllowedAuthURLsAndSanitizesErrors() {
        let codexLine = "\u{001B}[32mhttps://auth.openai.com/oauth/authorize?client_id=abc&state=xyz.\u{001B}[0m"
        let codexURL = HarnessLoginOutput.extractAuthURL(from: codexLine)
        XCTAssertEqual(codexURL?.host, "auth.openai.com")
        XCTAssertEqual(codexURL?.absoluteString, "https://auth.openai.com/oauth/authorize?client_id=abc&state=xyz")

        let claudeURL = HarnessLoginOutput.extractAuthURL(from: "Open https://claude.ai/oauth/authorize?state=123)")
        XCTAssertEqual(claudeURL?.host, "claude.ai")
        XCTAssertEqual(claudeURL?.absoluteString, "https://claude.ai/oauth/authorize?state=123")

        XCTAssertNil(HarnessLoginOutput.extractAuthURL(from: "http://auth.openai.com/oauth/authorize"))
        XCTAssertNil(HarnessLoginOutput.extractAuthURL(from: "https://evil.example.com/oauth/authorize"))

        let rawErr = "Visit https://auth.openai.com/oauth/authorize?state=supersecret\nError: port 1455 failed"
        let sanitized = HarnessLoginOutput.sanitizeErrorMessage(rawErr, provider: .codex)
        XCTAssertFalse(sanitized.contains("supersecret"))
        XCTAssertEqual(sanitized, "Error: port 1455 failed")

        let urlOnlyErr = "Error opening https://claude.ai/oauth/authorize?state=secretvalue"
        let sanitizedURL = HarnessLoginOutput.sanitizeErrorMessage(urlOnlyErr, provider: .claude)
        XCTAssertFalse(sanitizedURL.contains("secretvalue"))
        XCTAssertTrue(sanitizedURL.contains("[sign-in link]"))

        XCTAssertEqual(
            HarnessLoginOutput.shellCommand(for: .antigravity, plan: nil),
            "agy login && agy login --status >/dev/null 2>&1"
        )
        XCTAssertNil(HarnessLoginOutput.shellCommand(for: .unknown("other"), plan: nil))
    }

}

/// Runs `process` and returns its exit status as soon as it exits. Foundation's
/// `waitUntilExit()` polls a run loop in 50 ms steps on Linux, so each wait cost up to 50 ms
/// more than the script took; the termination handler fires on exit. A script that has not
/// exited after 10 s is terminated and fails the test.
private func runToExit(_ process: Process, file: StaticString = #filePath, line: UInt = #line) throws -> Int32 {
    let exited = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in exited.signal() }
    try process.run()
    if exited.wait(timeout: .now() + 10) == .timedOut {
        process.terminate()
        XCTFail("The script did not exit within 10 s.", file: file, line: line)
        _ = exited.wait(timeout: .now() + 5)
        return -1
    }
    return process.terminationStatus
}
