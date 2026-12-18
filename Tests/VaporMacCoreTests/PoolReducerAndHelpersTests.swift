// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class PoolReducerAndHelpersTests: XCTestCase {
    // MARK: - DaemonEndpoint

    func testDaemonEndpointHTTPAndWSLoopback() {
        let http = DaemonEndpoint.parse("http://127.0.0.1:7780")
        XCTAssertNotNil(http)
        XCTAssertTrue(http!.isLocalLoopback)
        XCTAssertEqual(http!.httpBaseURL?.absoluteString, "http://127.0.0.1:7780")
        XCTAssertEqual(http!.wsEventsURL?.absoluteString, "ws://127.0.0.1:7780/v1/events")
        XCTAssertNil(http!.unixSocketPath)

        let ws = DaemonEndpoint.parse("ws://localhost:7780")
        XCTAssertNotNil(ws)
        XCTAssertTrue(ws!.isLocalLoopback)
        XCTAssertEqual(ws!.httpBaseURL?.absoluteString, "http://localhost:7780")
        XCTAssertEqual(ws!.wsEventsURL?.absoluteString, "ws://localhost:7780/v1/events")

        let ipv6 = DaemonEndpoint.parse("http://[::1]:7780")
        XCTAssertNotNil(ipv6)
        XCTAssertTrue(ipv6!.isLocalLoopback)

        let remote = DaemonEndpoint.parse("https://vapor.internal:8443")
        XCTAssertNotNil(remote)
        XCTAssertFalse(remote!.isLocalLoopback)
        XCTAssertEqual(remote!.httpBaseURL?.absoluteString, "https://vapor.internal:8443")
        XCTAssertEqual(remote!.wsEventsURL?.absoluteString, "wss://vapor.internal:8443/v1/events")
    }

    func testDaemonEndpointUnixSocketAndInvalid() {
        let unix = DaemonEndpoint.parse("unix:///tmp/vapord.sock")
        XCTAssertNotNil(unix)
        XCTAssertTrue(unix!.isLocalLoopback)
        XCTAssertEqual(unix!.unixSocketPath, "/tmp/vapord.sock")
        XCTAssertNil(unix!.httpBaseURL)
        XCTAssertNil(unix!.wsEventsURL)

        XCTAssertNil(DaemonEndpoint.parse(""))
        XCTAssertNil(DaemonEndpoint.parse("   "))
        XCTAssertNil(DaemonEndpoint.parse("ftp://127.0.0.1:7780"))
        XCTAssertNil(DaemonEndpoint.parse("unix://relative/path"))
        XCTAssertNil(DaemonEndpoint.parse("unix:///"))
    }

    // MARK: - ReconnectBackoff

    func testReconnectBackoffBounds() {
        XCTAssertEqual(ReconnectBackoff.delay(forAttempt: -5), 1.0)
        XCTAssertEqual(ReconnectBackoff.delay(forAttempt: 0), 1.0)
        XCTAssertEqual(ReconnectBackoff.delay(forAttempt: 1), 1.0)
        XCTAssertEqual(ReconnectBackoff.delay(forAttempt: 2), 2.0)
        XCTAssertEqual(ReconnectBackoff.delay(forAttempt: 3), 4.0)
        XCTAssertEqual(ReconnectBackoff.delay(forAttempt: 4), 8.0)
        XCTAssertEqual(ReconnectBackoff.delay(forAttempt: 5), 16.0)
        XCTAssertEqual(ReconnectBackoff.delay(forAttempt: 6), 30.0)
        XCTAssertEqual(ReconnectBackoff.delay(forAttempt: 100), 30.0)
        XCTAssertEqual(ReconnectBackoff.delay(forAttempt: Int.max), 30.0)
    }

    // MARK: - PoolReducer & NotificationPolicy

    func testReducerDoesNotNotifyBeforeInitialSnapshotOrOnSnapshot() {
        var state = PoolState()
        XCTAssertEqual(state.statusBadge, .offline)

        PoolReducer.markConnected(state: &state)
        XCTAssertFalse(state.hasInitialSnapshot)

        // Events arriving before initial snapshot must NOT emit notifications.
        let preSnapshotIntents = PoolReducer.reduce(
            state: &state,
            event: .limitHit(sessionId: "s1", accountId: "claude:work", provider: .claude, reason: "5h"),
            nowSecs: 100
        )
        XCTAssertTrue(preSnapshotIntents.isEmpty)

        // Initial snapshot itself must NOT emit notifications, even with limited / reset-eligible accounts.
        let limitedAccount = AccountRecord(
            id: "claude:work",
            label: "work@example.com",
            provider: .claude,
            readiness: .limited(resetsAtSecs: 500, reason: "5h limit"),
            usage: UsageSnapshot(observedAtSecs: 100, earnedResetAvailable: true)
        )
        let snapshotIntents = PoolReducer.reduce(
            state: &state,
            event: .snapshot(PoolSnapshot(generatedAtSecs: 100, accounts: [limitedAccount])),
            nowSecs: 100
        )
        XCTAssertTrue(snapshotIntents.isEmpty)
        XCTAssertTrue(state.hasInitialSnapshot)
        // Account housekeeping never raises the menu bar badge; only a waiting session does.
        XCTAssertEqual(state.statusBadge, .healthy)
    }

    func testReducerNotificationCooldownsAndDeterministicIdentifiers() {
        var state = PoolState()
        let work = AccountRecord(id: "claude:work", label: "work@example.com", provider: .claude, readiness: .ready)
        let team = AccountRecord(id: "codex:team", label: "team@example.com", provider: .codex, readiness: .ready)

        _ = PoolReducer.reduce(
            state: &state,
            event: .snapshot(PoolSnapshot(generatedAtSecs: 1_000, accounts: [work, team])),
            nowSecs: 1_000
        )
        XCTAssertEqual(state.statusBadge, .healthy)

        // Limit hit: emits with deterministic identifier, then suppressed for 60s
        let limit1 = PoolReducer.reduce(
            state: &state,
            event: .limitHit(sessionId: "s1", accountId: "claude:work", provider: .claude, reason: "5h reached"),
            nowSecs: 1_010
        )
        XCTAssertEqual(limit1.count, 1)
        XCTAssertEqual(limit1[0].identifier, "limit_hit:claude:work")
        XCTAssertEqual(limit1[0].category, NotificationPolicy.limitHitCategory)
        XCTAssertEqual(state.statusBadge, .healthy)

        let limit2 = PoolReducer.reduce(
            state: &state,
            event: .limitHit(sessionId: "s2", accountId: "claude:work", provider: .claude, reason: "5h reached"),
            nowSecs: 1_069
        )
        XCTAssertTrue(limit2.isEmpty)

        let limit3 = PoolReducer.reduce(
            state: &state,
            event: .limitHit(sessionId: "s3", accountId: "claude:work", provider: .claude, reason: "5h reached"),
            nowSecs: 1_070
        )
        XCTAssertEqual(limit3.count, 1)

        // Reset eligible: 300s cooldown
        let reset1 = PoolReducer.reduce(
            state: &state,
            event: .resetEligible(accountId: "claude:work", provider: .claude, claimUrl: nil),
            nowSecs: 1_100
        )
        XCTAssertEqual(reset1.count, 1)
        XCTAssertEqual(reset1[0].identifier, "reset_eligible:claude:work")
        XCTAssertEqual(reset1[0].category, NotificationPolicy.resetEligibleCategory)

        let reset2 = PoolReducer.reduce(
            state: &state,
            event: .resetEligible(accountId: "claude:work", provider: .claude, claimUrl: nil),
            nowSecs: 1_399
        )
        XCTAssertTrue(reset2.isEmpty)

        let reset3 = PoolReducer.reduce(
            state: &state,
            event: .resetEligible(accountId: "claude:work", provider: .claude, claimUrl: nil),
            nowSecs: 1_400
        )
        XCTAssertEqual(reset3.count, 1)

        // Handoff committed: deduped by session_id:swap_epoch AND 5s cooldown per account
        let receipt1 = HandoffReceipt(
            sessionId: "sess-1",
            swapEpoch: 1,
            fromAccount: "claude:work",
            toAccount: "codex:team",
            toProvider: .codex,
            committedAtSecs: 1_500
        )
        let handoff1 = PoolReducer.reduce(state: &state, event: .handoffCommitted(receipt1), nowSecs: 1_500)
        XCTAssertEqual(handoff1.count, 1)
        XCTAssertEqual(handoff1[0].identifier, "handoff:sess-1:1")

        // Exact duplicate never notifies again even well after 5s
        let handoffDup = PoolReducer.reduce(state: &state, event: .handoffCommitted(receipt1), nowSecs: 2_000)
        XCTAssertTrue(handoffDup.isEmpty)

        // Distinct handoff to same target account within 5s is suppressed
        let receipt2 = HandoffReceipt(
            sessionId: "sess-2",
            swapEpoch: 1,
            fromAccount: "claude:work",
            toAccount: "codex:team",
            toProvider: .codex,
            committedAtSecs: 1_503
        )
        let handoffTooSoon = PoolReducer.reduce(state: &state, event: .handoffCommitted(receipt2), nowSecs: 1_503)
        XCTAssertTrue(handoffTooSoon.isEmpty)

        let receipt3 = HandoffReceipt(
            sessionId: "sess-3",
            swapEpoch: 1,
            fromAccount: "claude:work",
            toAccount: "codex:team",
            toProvider: .codex,
            committedAtSecs: 1_505
        )
        let handoffAfterCooldown = PoolReducer.reduce(state: &state, event: .handoffCommitted(receipt3), nowSecs: 1_505)
        XCTAssertEqual(handoffAfterCooldown.count, 1)
        XCTAssertEqual(handoffAfterCooldown[0].identifier, "handoff:sess-3:1")
    }

    func testReducerUpdatesLeasesAccountsAndUsage() {
        var state = PoolState()
        let acc = AccountRecord(id: "claude:work", label: "work", provider: .claude, readiness: .ready)
        _ = PoolReducer.reduce(state: &state, event: .snapshot(PoolSnapshot(generatedAtSecs: 10, accounts: [acc])), nowSecs: 10)

        let lease = Lease(
            token: 42,
            sessionId: "s1",
            hostId: "mac",
            accountId: "claude:work",
            provider: .claude,
            tier: .frontier,
            acquiredAtSecs: 10,
            expiresAtSecs: 310
        )
        _ = PoolReducer.reduce(state: &state, event: .leaseAcquired(lease), nowSecs: 11)
        XCTAssertEqual(state.leases.count, 1)

        let usage = UsageSnapshot(
            observedAtSecs: 12,
            fiveHour: QuotaWindow(used: 4_500, resetsAtSecs: 18_000, windowSecs: 18_000)
        )
        _ = PoolReducer.reduce(state: &state, event: .usageObserved(accountId: "claude:work", provider: .claude, usage: usage), nowSecs: 12)
        XCTAssertEqual(state.accounts.first?.usage?.fiveHour?.used, 4_500)

        _ = PoolReducer.reduce(state: &state, event: .leaseReleased(token: 42, sessionId: "s1"), nowSecs: 13)
        XCTAssertTrue(state.leases.isEmpty)
    }

    // MARK: - AccountSlug

    func testClaudeSignInRenewalBoundary() {
        var login = AccountRecord(id: "claude:one", label: "One", provider: .claude, readiness: .ready)
        let week: UInt64 = 7 * 86_400
        login.facets["vapor-claude-login"] = .object(["expires_at_secs": .int(Int64(week + 100))])
        XCTAssertFalse(login.needsClaudeRenewal(at: 99))
        XCTAssertTrue(login.needsClaudeRenewal(at: 100))
        XCTAssertTrue(login.needsClaudeRenewal(at: .max))
    }

    func testAccountSlugSanitizationCollisionAndTraversalSafety() {
        XCTAssertEqual(AccountSlug.slugify("Work@Example.COM"), "work-example-com")
        XCTAssertEqual(AccountSlug.slugify("  ../../etc/passwd  "), "etc-passwd")
        XCTAssertEqual(AccountSlug.slugify("///...///"), "account")
        XCTAssertEqual(AccountSlug.slugify(""), "account")

        let longLabel = String(repeating: "a", count: 50)
        let slug1 = AccountSlug.slugify(longLabel)
        XCTAssertEqual(slug1.count, 32)

        let slug2 = AccountSlug.slugify(longLabel, existingIds: [slug1])
        XCTAssertLessThanOrEqual(slug2.count, 32)
        XCTAssertTrue(slug2.hasSuffix("-2"))
        XCTAssertNotEqual(slug1, slug2)

        let deduped = AccountSlug.slugify("work", existingIds: ["work", "work-2"])
        XCTAssertEqual(deduped, "work-3")
    }

    // MARK: - ProfileLoginPlan

    func testProfileLoginPlanClaudeCodexAndAntigravityRejection() throws {
        let claudePlan = try ProfileLoginPlan.build(
            provider: .claude,
            label: "work@example.com",
            homeDirectory: "/Users/dev",
            existingIds: ["claude:work-example-com"]
        )
        XCTAssertEqual(claudePlan.slug, "work-example-com-2")
        XCTAssertEqual(claudePlan.accountId, "claude:work-example-com-2")
        XCTAssertEqual(claudePlan.profileDir, "/Users/dev/.config/vapor/profiles/claude/work-example-com-2")
        XCTAssertEqual(claudePlan.envVarName, "CLAUDE_CONFIG_DIR")
        XCTAssertTrue(claudePlan.scriptContents.hasPrefix("#!/bin/zsh -l\n"))
        XCTAssertTrue(claudePlan.scriptContents.contains("trap 'rm -f \"$0\"' EXIT"))
        XCTAssertTrue(claudePlan.scriptContents.contains("export CLAUDE_CONFIG_DIR="))
        XCTAssertTrue(claudePlan.scriptContents.contains("claude auth login"))

        let codexPlan = try ProfileLoginPlan.build(
            provider: .codex,
            label: "team",
            homeDirectory: "/Users/dev"
        )
        XCTAssertEqual(codexPlan.envVarName, "CODEX_HOME")
        XCTAssertEqual(codexPlan.profileDir, "/Users/dev/.config/vapor/profiles/codex/team")
        XCTAssertTrue(codexPlan.scriptContents.contains("export CODEX_HOME="))
        XCTAssertTrue(codexPlan.scriptContents.contains("cli_auth_credentials_store=\"file\""))
        XCTAssertTrue(codexPlan.scriptContents.contains("codex -c 'cli_auth_credentials_store=\"file\"' login"))
        XCTAssertTrue(codexPlan.scriptContents.contains("codex -c 'cli_auth_credentials_store=\"file\"' login status"))

        // AccountRecord preserves unknown facets, parses exclusive-slot metadata, and omits empty facets.
        let slotJSON = """
        {
          "id": "agy:alice-example",
          "label": "alice@example.com",
          "provider": "antigravity",
          "pinned_host": "local",
          "readiness": "ready",
          "active_sessions": 0,
          "active_frontier_sessions": 0,
          "supports_images": false,
          "facets": {
            "vapor-exclusive-slot": {
              "state": "active",
              "email": "alice@example.com",
              "browser_profile": "agy:alice-example"
            },
            "vapor-claude-login": {
              "expires_at_secs": 1800000000
            },
            "custom-plugin": { "flag": true }
          }
        }
        """
        let decoded = try JSONDecoder().decode(AccountRecord.self, from: Data(slotJSON.utf8))
        XCTAssertEqual(decoded.exclusiveSlot?.state, .active)
        XCTAssertEqual(decoded.exclusiveSlot?.browserProfile, "agy:alice-example")
        XCTAssertEqual(decoded.claudeLoginExpiresAtSecs, 1_800_000_000)
        XCTAssertEqual(decoded.facets["custom-plugin"]?["flag"], .bool(true))
        let reencoded = try JSONEncoder().encode(decoded)
        let roundTripped = try JSONDecoder().decode(AccountRecord.self, from: reencoded)
        XCTAssertEqual(roundTripped.facets, decoded.facets)

        let emptyFacets = AccountRecord(id: "claude:work", label: "Work", provider: .claude, readiness: .ready)
        let emptyData = try JSONEncoder().encode(emptyFacets)
        let emptyString = String(decoding: emptyData, as: UTF8.self)
        XCTAssertFalse(emptyString.contains("\"facets\""))

        // Out-of-range, negative, and fractional expiry doubles return nil instead of trapping.
        for bad in ["1e30", "18446744073709551615", "-5", "1800000000.5"] {
            let badJSON = slotJSON.replacingOccurrences(of: "1800000000", with: bad)
            let badDecoded = try JSONDecoder().decode(AccountRecord.self, from: Data(badJSON.utf8))
            XCTAssertNil(badDecoded.claudeLoginExpiresAtSecs, "expected nil for \(bad)")
        }
        let withNative = AccountRecord(
            id: "agy:local",
            label: "Antigravity (local)",
            provider: .antigravity,
            readiness: .ready,
            facets: ["vapor-native-login": .object(["email": .string("  Alice@Example.COM ")])]
        )
        XCTAssertEqual(withNative.nativeLoginEmail, "alice@example.com")

        // spec[verify harness.identity.not-fungible]
        XCTAssertEqual(AccountSlug.slugifyEmail("alice@example.com"), "alice-example")
        XCTAssertEqual(AccountSlug.slugifyEmail("bob@mail.example"), "bob-mail")
        XCTAssertEqual(AccountSlug.slugifyEmail("  Dev+Tag@Sub.Example.ORG "), "dev-tag-sub-example")
        XCTAssertEqual(AccountSlug.slugifyEmail("user@localhost"), "user-localhost")
        XCTAssertEqual(AccountSlug.slugifyEmail(String(repeating: "a", count: 40) + "@example.com"),
                       String(repeating: "a", count: 40) + "-example")
        for invalid in ["üser@example.com", String(repeating: "a", count: 255) + "@b", "not-an-email", "@example.com", "user@", "a@b@c.com", "user@.com", "user@example.com.", "user@a..b.com"] {
            XCTAssertNil(AccountSlug.slugifyEmail(invalid), "expected nil for \(invalid)")
        }
        XCTAssertEqual(
            AccountSlug.defaultHarnessId(provider: .antigravity, email: "alice@example.com", existingIds: ["agy:alice-example"]),
            "agy:alice-example-2"
        )
        let parked = AccountRecord(id: "agy:alice-example", label: "alice@example.com", provider: .antigravity, readiness: .ready)
            .withExclusiveSlot(ExclusiveSlotMeta(state: .parked, email: "alice@example.com", browserProfile: "agy:alice-example"))
        XCTAssertEqual(parked.exclusiveSlot?.state, .parked)

        XCTAssertThrowsError(
            try ProfileLoginPlan.build(provider: .antigravity, label: "local", homeDirectory: "/Users/dev")
        ) { error in
            XCTAssertEqual(error as? ProfileLoginError, .unsupportedProvider(.antigravity))
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
    }

    // MARK: - LocalDaemonDiscovery & DurationFormatter

    func testLocalDaemonDiscovery() {
        let candidates = LocalDaemonDiscovery.candidatePaths(homeDirectory: "/Users/dev")
        XCTAssertEqual(candidates, [
            "/Users/dev/.local/bin/vapord",
            "/opt/homebrew/bin/vapord",
            "/usr/local/bin/vapord",
        ])

        let found = LocalDaemonDiscovery.findExecutable(homeDirectory: "/Users/dev") { path in
            path == "/opt/homebrew/bin/vapord"
        }
        XCTAssertEqual(found, "/opt/homebrew/bin/vapord")

        XCTAssertTrue(LocalDaemonDiscovery.isTranslocatedOrDMG(bundlePath: "/Volumes/Vapor/Vapor.app"))
        XCTAssertTrue(LocalDaemonDiscovery.isTranslocatedOrDMG(
            bundlePath: "/private/var/folders/ab/cd/T/AppTranslocation/1234/d/Vapor.app"
        ))
        XCTAssertFalse(LocalDaemonDiscovery.isTranslocatedOrDMG(bundlePath: "/Applications/Vapor.app"))
    }

    func testDurationFormatter() {
        XCTAssertEqual(DurationFormatter.formatResetCountdown(resetsAtSecs: 100, nowSecs: 100), "now")
        XCTAssertEqual(DurationFormatter.formatResetCountdown(resetsAtSecs: 90, nowSecs: 100), "now")
        XCTAssertEqual(DurationFormatter.formatRemaining(seconds: 0), "now")
        XCTAssertEqual(DurationFormatter.formatRemaining(seconds: 45), "<1m")
        XCTAssertEqual(DurationFormatter.formatRemaining(seconds: 45 * 60), "45m")
        XCTAssertEqual(DurationFormatter.formatRemaining(seconds: 2 * 3600), "2h")
        XCTAssertEqual(DurationFormatter.formatRemaining(seconds: 2 * 3600 + 14 * 60), "2h 14m")
        XCTAssertEqual(DurationFormatter.formatRemaining(seconds: 24 * 3600), "1d")
        XCTAssertEqual(DurationFormatter.formatRemaining(seconds: 2 * 86400 + 5 * 3600), "2d 5h")

        XCTAssertEqual(DurationFormatter.formatElapsed(since: 100, nowSecs: 100), "now")
        XCTAssertEqual(DurationFormatter.formatElapsed(since: 120, nowSecs: 100), "now")
        XCTAssertEqual(DurationFormatter.formatElapsed(since: 100, nowSecs: 142), "42s")
        XCTAssertEqual(DurationFormatter.formatElapsed(since: 100, nowSecs: 100 + 5 * 60), "5m")
        XCTAssertEqual(DurationFormatter.formatElapsed(since: 100, nowSecs: 100 + 2 * 3600 + 14 * 60), "2h 14m")
    }

    // MARK: - TaskReducer & RexFocusHelper

    private func makeTask(
        id: String,
        state: TaskState,
        createdAt: UInt64 = 1_000,
        updatedAt: UInt64
    ) -> TaskRecord {
        TaskRecord(
            id: id,
            prompt: "prompt \(id)",
            title: "title-\(id)",
            provider: .claude,
            cwd: "/Users/dev/src/vapor",
            project: "vapor",
            rexSession: "vapor",
            rexWindow: "main",
            rexBlock: "blk-\(id)",
            accountId: "claude:work",
            sessionId: "sess-\(id)",
            pid: 1000,
            state: state,
            headline: "Working on \(id)",
            createdAtSecs: createdAt,
            updatedAtSecs: updatedAt
        )
    }

    func testTaskSortingActiveFirstThenInactiveAndCapAt100() {
        var state = PoolState()
        let tExitedNew = makeTask(id: "exited-new", state: .exited, updatedAt: 5_000)
        let tFailedOld = makeTask(id: "failed-old", state: .failed, updatedAt: 2_000)
        let tWorkingOld = makeTask(id: "working-old", state: .working, updatedAt: 1_500)
        let tWaitingNew = makeTask(id: "waiting-new", state: .waiting, updatedAt: 3_000)
        let tLaunchingMid = makeTask(id: "launching-mid", state: .launching, updatedAt: 2_500)
        let tIdle = makeTask(id: "idle-older", state: .idle, updatedAt: 1_200)

        PoolReducer.setTasks(
            state: &state,
            tasks: [tExitedNew, tFailedOld, tWorkingOld, tWaitingNew, tLaunchingMid, tIdle]
        )

        XCTAssertEqual(
            state.tasks.map(\.id),
            ["waiting-new", "launching-mid", "working-old", "idle-older", "exited-new", "failed-old"]
        )

        // Cap at 100 tasks: 120 tasks -> 100 kept (all active + newest inactive)
        var many: [TaskRecord] = []
        for i in 0..<120 {
            let isActive = i < 40
            many.append(
                makeTask(
                    id: String(format: "t-%03d", i),
                    state: isActive ? .working : .exited,
                    updatedAt: UInt64(10_000 + i)
                )
            )
        }
        PoolReducer.setTasks(state: &state, tasks: many)
        XCTAssertEqual(state.tasks.count, PoolState.maxTrackedTasks)
        // First 40 should be the active tasks (t-039 down to t-000)
        XCTAssertEqual(state.tasks.first?.id, "t-039")
        XCTAssertEqual(state.tasks[39].id, "t-000")
        // Next 60 should be the newest inactive tasks (t-119 down to t-060)
        XCTAssertEqual(state.tasks[40].id, "t-119")
        XCTAssertEqual(state.tasks.last?.id, "t-060")
    }

    func testLiveEditsKeepTheSameOrderAndCapAsASortedSnapshot() {
        var state = PoolState()
        // A caller may supply unordered rows or edit the public list between events.
        state.tasks = (0..<PoolState.maxTrackedTasks).map {
            makeTask(id: "row-\($0)", state: .working, updatedAt: UInt64($0 % 9))
        }
        func check(_ edit: TaskRecord, line: UInt = #line) {
            var full = state.tasks
            if let index = full.firstIndex(where: { $0.hostIdentity == edit.hostIdentity }) {
                full[index] = edit
            } else {
                full.append(edit)
            }
            let revision = state.sessionListRevision
            _ = PoolReducer.reduce(state: &state, event: .taskUpdated(edit), nowSecs: 100)
            XCTAssertEqual(state.tasks, PoolReducer.sortAndCapTasks(full), line: line)
            XCTAssertNotEqual(state.sessionListRevision, revision, line: line)
        }
        check(makeTask(id: "row-0", state: .working, updatedAt: 15))
        check(makeTask(id: "row-8", state: .exited, updatedAt: 16))
        check(makeTask(id: "row-8", state: .working, updatedAt: 16))
        check(makeTask(id: "row-8", state: .idle, updatedAt: 16))
        check(makeTask(id: "too-old", state: .failed, updatedAt: 1))
        check(makeTask(id: "first", state: .working, updatedAt: 20))
        let untouched = state
        state.tasks.swapAt(1, 7)
        check(makeTask(id: "new", state: .working, updatedAt: 8))
        XCTAssertEqual(untouched.tasks.first?.id, "first")
        state.tasks = []
        check(makeTask(id: "only", state: .idle, updatedAt: 1))
        check(makeTask(id: "second", state: .working, updatedAt: 2))
    }

    func testTaskUpdatedRemovedAndProjectsReducer() {
        var state = PoolState()
        _ = PoolReducer.reduce(
            state: &state,
            event: .snapshot(PoolSnapshot(generatedAtSecs: 1_000)),
            nowSecs: 1_000
        )

        let t1 = makeTask(id: "t1", state: .launching, updatedAt: 1_001)
        let intents1 = PoolReducer.reduce(state: &state, event: .taskUpdated(t1), nowSecs: 1_001)
        XCTAssertTrue(intents1.isEmpty)
        XCTAssertEqual(state.tasks, [t1])

        let t2 = makeTask(id: "t2", state: .working, updatedAt: 1_005)
        _ = PoolReducer.reduce(state: &state, event: .taskUpdated(t2), nowSecs: 1_005)
        XCTAssertEqual(state.tasks.map(\.id), ["t2", "t1"])

        // Upsert t1 to exited: moves after active t2 even with higher timestamp
        let t1Exited = makeTask(id: "t1", state: .exited, updatedAt: 1_020)
        _ = PoolReducer.reduce(state: &state, event: .taskUpdated(t1Exited), nowSecs: 1_020)
        XCTAssertEqual(state.tasks.map(\.id), ["t2", "t1"])
        XCTAssertEqual(state.tasks.last?.state, .exited)

        // Remove t2
        let removeIntents = PoolReducer.reduce(state: &state, event: .taskRemoved(taskId: "t2"), nowSecs: 1_025)
        XCTAssertTrue(removeIntents.isEmpty)
        XCTAssertEqual(state.tasks.map(\.id), ["t1"])

        // Removing missing ID is a safe no-op
        _ = PoolReducer.reduce(state: &state, event: .taskRemoved(taskId: "missing"), nowSecs: 1_026)
        XCTAssertEqual(state.tasks.map(\.id), ["t1"])

        // Projects sorting: active Rex sessions first, then alphabetical
        PoolReducer.setProjects(
            state: &state,
            projects: [
                ProjectInfo(name: "zeta", path: "/Users/dev/src/zeta", activeRexSession: false),
                ProjectInfo(name: "vapor", path: "/Users/dev/src/vapor", activeRexSession: true),
                ProjectInfo(name: "alpha", path: "/Users/dev/src/alpha", activeRexSession: false),
                ProjectInfo(name: "rex", path: "/Users/dev/src/rex", activeRexSession: true),
            ]
        )
        XCTAssertEqual(state.projects.map(\.name), ["rex", "vapor", "alpha", "zeta"])
    }

    func testTaskUpdatedMonotonicityGuardRejectsStaleUpdates() {
        var state = PoolState()
        let newer = makeTask(id: "t1", state: .working, updatedAt: 2_000)
        _ = PoolReducer.reduce(state: &state, event: .taskUpdated(newer), nowSecs: 2_000)
        XCTAssertEqual(state.tasks.first?.state, .working)
        XCTAssertEqual(state.tasks.first?.updatedAtSecs, 2_000)

        // Out-of-order stale update must be ignored
        let stale = makeTask(id: "t1", state: .launching, updatedAt: 1_999)
        let staleIntents = PoolReducer.reduce(state: &state, event: .taskUpdated(stale), nowSecs: 2_001)
        XCTAssertTrue(staleIntents.isEmpty)
        XCTAssertEqual(state.tasks.first?.state, .working)
        XCTAssertEqual(state.tasks.first?.updatedAtSecs, 2_000)

        // Equal timestamp update is accepted (latest same-second state transition)
        let sameSecond = makeTask(id: "t1", state: .waiting, updatedAt: 2_000)
        _ = PoolReducer.reduce(state: &state, event: .taskUpdated(sameSecond), nowSecs: 2_002)
        XCTAssertEqual(state.tasks.first?.state, .waiting)

        // Strictly newer timestamp update is accepted
        let finished = makeTask(id: "t1", state: .exited, updatedAt: 2_050)
        _ = PoolReducer.reduce(state: &state, event: .taskUpdated(finished), nowSecs: 2_050)
        XCTAssertEqual(state.tasks.first?.state, .exited)
        XCTAssertEqual(state.tasks.first?.updatedAtSecs, 2_050)
    }

    func testProjectInfoIdUsesPath() {
        let p1 = ProjectInfo(name: "app", path: "/Users/dev/work/app", activeRexSession: true)
        let p2 = ProjectInfo(name: "app", path: "/Users/dev/personal/app", activeRexSession: false)
        XCTAssertEqual(p1.id, "/Users/dev/work/app")
        XCTAssertEqual(p2.id, "/Users/dev/personal/app")
        XCTAssertNotEqual(p1.id, p2.id)
    }

    func testRexFocusHelperAppleScriptEscaping() {
        XCTAssertEqual(
            RexFocusHelper.appleScriptCommand(sessionLabel: "vapor"),
            #"tell application "Rex" to show "vapor""#
        )
        XCTAssertEqual(
            RexFocusHelper.appleScriptCommand(sessionLabel: #"proj "quoted" \ path"#),
            #"tell application "Rex" to show "proj \"quoted\" \\ path""#
        )
        XCTAssertEqual(
            RexFocusHelper.appleScriptCommand(sessionLabel: "line1\nline2\rline3"),
            #"tell application "Rex" to show "line1 line2 line3""#
        )
        XCTAssertEqual(
            RexFocusHelper.appleScriptCommand(sessionLabel: "a\0b\u{2028}c\u{2029}d"),
            #"tell application "Rex" to show "abcd""#
        )
    }

    func testRexFocusScriptLooksUpTheSessionByIdThenByLabel() {
        XCTAssertEqual(
            RexFocusHelper.appleScript(session: "session:01a2-8f2c", label: "api"),
            """
            tell application "Rex"
                try
                    show (first session whose id ends with "01a2-8f2c")
                on error
                    try
                        set candidates to (every session whose name is "api")
                        if (count of candidates) is not 1 then error "No one session has that name." number -1728
                        show (item 1 of candidates)
                    on error errMsg number errNum
                        activate
                        error errMsg number errNum
                    end try
                end try
            end tell
            """
        )
        // A daemon before 0.5 sends the label in the session field and no label.
        let old = RexFocusHelper.appleScript(session: "vapor", label: nil)
        XCTAssertTrue(old.contains(#"show (first session whose id ends with "vapor")"#))
        XCTAssertTrue(old.contains(#"every session whose name is "vapor""#))
        // No session found: nothing to look up by id, the label or just Rex itself.
        XCTAssertEqual(
            RexFocusHelper.appleScript(session: "", label: "api"),
            """
            tell application "Rex"
                try
                    set candidates to (every session whose name is "api")
                    if (count of candidates) is not 1 then error "No one session has that name." number -1728
                    show (item 1 of candidates)
                on error errMsg number errNum
                    activate
                    error errMsg number errNum
                end try
            end tell
            """
        )
        XCTAssertFalse(RexFocusHelper.appleScript(session: "", label: nil).contains("show"))
        // Quotes in a label cannot end the string early.
        XCTAssertTrue(
            RexFocusHelper.appleScript(session: #"a"b"#, label: #"x" & (do shell script "id") & ""#)
                .contains(#"name is "x\" & (do shell script \"id\") & \"""#)
        )
    }

    /// Rex allows two sessions with one label, and its `show "label"` takes the first.
    /// The script never hands Rex a bare label: it shows a session by name only when
    /// one session has that name.
    func testRexFocusScriptNeverShowsTheFirstOfSeveralSessionsWithOneName() {
        for script in [
            RexFocusHelper.appleScript(session: "session:01a2", label: "vapor"),
            RexFocusHelper.appleScript(session: "vapor", label: nil),
            RexFocusHelper.appleScript(session: "", label: "vapor"),
        ] {
            XCTAssertFalse(script.contains(#"show "vapor""#), script)
            XCTAssertTrue(script.contains("if (count of candidates) is not 1 then error"), script)
        }
    }

    func testRexFocusFailureNamesTheAutomationSetting() {
        XCTAssertTrue(RexFocusHelper.failureMessage(errorCode: -1743).contains("Automation"))
        XCTAssertFalse(RexFocusHelper.failureMessage(errorCode: -1728).contains("Automation"))
    }

    func testLocalVaporCLIDiscoveryCandidatesAndLookup() {
        XCTAssertEqual(
            LocalVaporCLIDiscovery.candidatePaths(homeDirectory: "/Users/dev/"),
            [
                "/Users/dev/.local/bin/vapor",
                "/opt/homebrew/bin/vapor",
                "/usr/local/bin/vapor",
            ]
        )
        XCTAssertEqual(
            LocalVaporCLIDiscovery.findExecutable(homeDirectory: "/Users/dev") { $0 == "/opt/homebrew/bin/vapor" },
            "/opt/homebrew/bin/vapor"
        )
        XCTAssertNil(LocalVaporCLIDiscovery.findExecutable(homeDirectory: "/Users/dev") { _ in false })
    }

    // MARK: - LocalBrowserDiscovery

    func testLocalBrowserDiscoveryPathsAndInstallScript() {
        let appPaths = LocalBrowserDiscovery.candidateAppPaths(homeDir: "/Users/dev/")
        XCTAssertEqual(appPaths, [
            "/Users/dev/Applications/VaporBrowser.app",
            "/Applications/VaporBrowser.app",
        ])

        let binaryPaths = LocalBrowserDiscovery.candidateBinaryPaths(homeDir: "/Users/dev")
        XCTAssertEqual(binaryPaths, [
            "/Users/dev/Applications/VaporBrowser.app/Contents/MacOS/vapor-browser",
            "/Applications/VaporBrowser.app/Contents/MacOS/vapor-browser",
            "/Users/dev/.local/bin/vapor-browser",
            "/opt/homebrew/bin/vapor-browser",
        ])

        let found = LocalBrowserDiscovery.findExecutable(homeDir: "/Users/dev") { path in
            path == "/Users/dev/.local/bin/vapor-browser"
        }
        XCTAssertEqual(found, "/Users/dev/.local/bin/vapor-browser")

        let notFound = LocalBrowserDiscovery.findExecutable(homeDir: "/Users/dev") { _ in false }
        XCTAssertNil(notFound)

        let script = LocalBrowserDiscovery.installScript()
        XCTAssertTrue(script.hasPrefix("#!/bin/zsh -l\n"))
        XCTAssertTrue(script.contains("trap 'rm -f \"$0\"' EXIT"))
        XCTAssertTrue(script.contains(LocalBrowserDiscovery.installCommand))
        let version = LocalBrowserDiscovery.pinnedVersion
        XCTAssertTrue(script.contains("vaportown/vapor-browser/v\(version)/scripts/install.sh"))
        XCTAssertTrue(script.contains("--version \(version) --vapor-plugin"))
    }

    func testBundledHelpersDiscoveryAndPluginManifest() {
        let bundle = "/Applications/Vapor.app"
        let browserPaths = LocalBrowserDiscovery.candidateBinaryPaths(homeDir: "/Users/test", bundlePath: bundle)
        XCTAssertEqual(browserPaths.first, "/Applications/Vapor.app/Contents/Helpers/VaporBrowser.app/Contents/MacOS/vapor-browser")

        let resetPaths = LocalPluginDiscovery.candidateClaudeResetPaths(homeDir: "/Users/test", bundlePath: bundle)
        XCTAssertEqual(resetPaths.first, "/Applications/Vapor.app/Contents/Helpers/VaporClaudeReset.app/Contents/MacOS/vapor-plugin-claude-reset")

        let found = LocalPluginDiscovery.findClaudeResetExecutable(
            homeDir: "/Users/test",
            bundlePath: bundle,
            isExecutable: { $0 == "/Applications/Vapor.app/Contents/Helpers/VaporClaudeReset.app/Contents/MacOS/vapor-plugin-claude-reset" }
        )
        XCTAssertEqual(found, "/Applications/Vapor.app/Contents/Helpers/VaporClaudeReset.app/Contents/MacOS/vapor-plugin-claude-reset")

        let manifest = LocalPluginDiscovery.renderClaudeResetManifest(executablePath: "/Applications/Vapor.app/Contents/Helpers/VaporClaudeReset.app/Contents/MacOS/vapor-plugin-claude-reset")
        XCTAssertTrue(manifest.contains("capabilities = [\"claim_reset:claude\"]"))
        XCTAssertTrue(manifest.contains("command = [\"/Applications/Vapor.app/Contents/Helpers/VaporClaudeReset.app/Contents/MacOS/vapor-plugin-claude-reset\"]"))

        XCTAssertTrue(LocalPluginDiscovery.isMissingClaimResetHandler(status: "unavailable", reason: "no claim_reset handler configured for provider 'claude'"))
        XCTAssertFalse(LocalPluginDiscovery.isMissingClaimResetHandler(status: "submitted", reason: nil))
        XCTAssertTrue(LocalPluginDiscovery.needsClaudeResetSignIn(status: "not_claimed", reason: "Claude session requires sign-in"))
        XCTAssertTrue(LocalPluginDiscovery.needsClaudeResetSignIn(status: "not_claimed", reason: "Claude requires browser verification in Vapor Browser"))
        XCTAssertFalse(LocalPluginDiscovery.needsClaudeResetSignIn(status: "not_offered", reason: "No reset available"))

        let doneHandoff = LocalBrowserDiscovery.parseLoginHandoffOutput(Data(#"{"status":"done","tabId":"tab_7"}"#.utf8))
        XCTAssertTrue(doneHandoff.completed)
        XCTAssertEqual(doneHandoff.tabId, "tab_7")
        let cancelledHandoff = LocalBrowserDiscovery.parseLoginHandoffOutput(Data(#"{"status":"cancelled","tabId":"tab_8"}"#.utf8))
        XCTAssertFalse(cancelledHandoff.completed)
        XCTAssertEqual(cancelledHandoff.tabId, "tab_8")

        // Manifest health inspection: missing, ok, stale, translocated
        XCTAssertEqual(
            LocalPluginDiscovery.inspectManifest(atPath: "/missing/plugin.toml", readContents: { _ in nil }),
            .missing
        )
        let okManifest = LocalPluginDiscovery.renderClaudeResetManifest(executablePath: "/Applications/Vapor.app/Contents/Helpers/VaporClaudeReset.app/Contents/MacOS/vapor-plugin-claude-reset")
        XCTAssertEqual(
            LocalPluginDiscovery.inspectManifest(
                atPath: "/ok/plugin.toml",
                readContents: { _ in okManifest },
                isExecutable: { $0.hasPrefix("/Applications/Vapor.app/") }
            ),
            .ok(executablePath: "/Applications/Vapor.app/Contents/Helpers/VaporClaudeReset.app/Contents/MacOS/vapor-plugin-claude-reset")
        )
        XCTAssertEqual(
            LocalPluginDiscovery.inspectManifest(
                atPath: "/stale/plugin.toml",
                readContents: { _ in okManifest },
                isExecutable: { _ in false }
            ),
            .stale(executablePath: "/Applications/Vapor.app/Contents/Helpers/VaporClaudeReset.app/Contents/MacOS/vapor-plugin-claude-reset")
        )
        let dmgManifest = LocalPluginDiscovery.renderClaudeResetManifest(executablePath: "/Volumes/Vapor/Vapor.app/Contents/Helpers/VaporClaudeReset.app/Contents/MacOS/vapor-plugin-claude-reset")
        XCTAssertEqual(
            LocalPluginDiscovery.inspectManifest(
                atPath: "/dmg/plugin.toml",
                readContents: { _ in dmgManifest },
                isExecutable: { _ in true }
            ),
            .translocated(executablePath: "/Volumes/Vapor/Vapor.app/Contents/Helpers/VaporClaudeReset.app/Contents/MacOS/vapor-plugin-claude-reset")
        )
        XCTAssertTrue(LocalPluginDiscovery.renderBrowserManifest(executablePath: "/Applications/Vapor.app/Contents/Helpers/VaporBrowser.app/Contents/MacOS/vapor-browser").contains("mode = \"mcp\""))

        // Clean account label formatting (strips (local) / (default))
        XCTAssertEqual(AccountDisplayFormatter.cleanLabel("Antigravity (local)"), "Antigravity")
        XCTAssertEqual(AccountDisplayFormatter.cleanLabel("Codex (default)"), "Codex")
        XCTAssertEqual(AccountDisplayFormatter.cleanLabel("benzguo"), "benzguo")
        XCTAssertTrue(AccountDisplayFormatter.isSystemLogin("Antigravity (local)"))
        XCTAssertTrue(AccountDisplayFormatter.isSystemLogin("Codex (default)"))
        XCTAssertFalse(AccountDisplayFormatter.isSystemLogin("benzguo"))
    }

    func testUsageFreshnessFormatterAndAutoSyncHeuristics() {
        let now: UInt64 = 1_765_001_000
        XCTAssertNil(
            UsageFreshnessFormatter.formatFreshness(
                accounts: [],
                lastSnapshotAtSecs: now,
                nowSecs: now,
                isSyncing: false
            )
        )
        XCTAssertFalse(
            UsageFreshnessFormatter.shouldAutoSync(
                accounts: [],
                lastSnapshotAtSecs: 0,
                nowSecs: now
            )
        )

        let freshAccount = AccountRecord(
            id: "claude:work",
            label: "work",
            provider: .claude,
            readiness: .ready,
            usage: UsageSnapshot(observedAtSecs: now - 8)
        )
        XCTAssertEqual(
            UsageFreshnessFormatter.formatFreshness(
                accounts: [freshAccount],
                lastSnapshotAtSecs: now - 30,
                nowSecs: now,
                isSyncing: false
            ),
            "synced just now"
        )
        XCTAssertEqual(
            UsageFreshnessFormatter.formatFreshness(
                accounts: [freshAccount],
                lastSnapshotAtSecs: now - 30,
                nowSecs: now,
                isSyncing: true
            ),
            "syncing…"
        )
        XCTAssertFalse(
            UsageFreshnessFormatter.shouldAutoSync(
                accounts: [freshAccount],
                lastSnapshotAtSecs: now - 8,
                nowSecs: now,
                maxAgeSecs: 45
            )
        )

        let staleAccount = AccountRecord(
            id: "claude:work",
            label: "work",
            provider: .claude,
            readiness: .ready,
            usage: UsageSnapshot(observedAtSecs: now - 125)
        )
        XCTAssertEqual(
            UsageFreshnessFormatter.formatFreshness(
                accounts: [staleAccount],
                lastSnapshotAtSecs: now - 125,
                nowSecs: now,
                isSyncing: false
            ),
            "synced 2m ago"
        )
        XCTAssertTrue(
            UsageFreshnessFormatter.shouldAutoSync(
                accounts: [staleAccount],
                lastSnapshotAtSecs: now - 125,
                nowSecs: now,
                maxAgeSecs: 45
            )
        )
    }

    func testTaskModelResolverUsesTheTaskHostForSharedAccountAndSessionIds() {
        let task = TaskRecord(id: "task", prompt: "fixture", title: "fixture", provider: .claude,
            cwd: "/fixture", project: "fixture", rexSession: "fixture", accountId: "claude:shared",
            sessionId: "same-session", state: .working, headline: "", createdAtSecs: 1, updatedAtSecs: 2,
            hostId: "b")
        let leases = [
            Lease(token: 1, sessionId: "same-session", hostId: "a", accountId: "claude:shared", provider: .claude,
                tier: .frontier, acquiredAtSecs: 1, expiresAtSecs: 3),
            Lease(token: 2, sessionId: "same-session", hostId: "b", accountId: "claude:shared", provider: .claude,
                tier: .standard, acquiredAtSecs: 1, expiresAtSecs: 3),
        ]
        XCTAssertEqual(TaskModelResolver.resolve(task: task, leases: leases).weight, .standard)
        let otherHost = AccountRecord(id: "claude:shared", label: "other", provider: .claude, hostId: "a",
            readiness: .ready, activeFrontierSessions: 1)
        XCTAssertEqual(TaskModelResolver.resolve(task: task, accounts: [otherHost]).weight, .standard)
    }

    // spec[verify sync.compat.released-apps+2]
    func testSessionDetailsAndBadgesNeverBorrowAnotherMacsHarness() {
        let first = "caf\u{e9}", second = "cafe\u{301}"
        func task(_ host: String?, provider: ProviderKind = .claude) -> TaskRecord {
            TaskRecord(id: "review", prompt: "Review", title: "Review", provider: provider, cwd: "/fixture",
                       project: "fixture", rexSession: "fixture", accountId: first, sessionId: first,
                       state: .working, headline: "", createdAtSecs: 1, updatedAtSecs: 2, hostId: host)
        }
        func row(_ host: String?, _ name: String, id: String? = nil, provider: ProviderKind = .claude) -> AccountRecord {
            AccountRecord(id: id ?? first, label: name, provider: provider, hostId: host,
                          readiness: .ready, activeFrontierSessions: 1)
        }
        let current = task(first)
        let work = row(first, "Work"), elsewhere = row(second, "Elsewhere")
        let wrongProvider = row(first, "Other provider", provider: .codex)
        for rows in [[elsewhere], [row("other", "Other Mac")], [wrongProvider], [row(first, "Alias", id: second)],
                     [row(nil, "Unqualified")], [work, work]] {
            XCTAssertNil(TaskModelResolver.account(for: current, in: rows, relay: true))
            XCTAssertEqual(TaskModelResolver.resolve(task: current, accounts: rows, relay: true).weight, .standard)
        }
        XCTAssertEqual(TaskModelResolver.account(for: current, in: [elsewhere, work], relay: true)?.label, "Work")
        XCTAssertEqual(TaskModelResolver.resolve(task: current, accounts: [elsewhere, work], relay: true).weight, .heavy)
        XCTAssertNil(TaskModelResolver.account(for: task(nil), in: [work], relay: true))
        XCTAssertNil(TaskModelResolver.account(for: task(""), in: [row("", "Empty")], relay: true))
        XCTAssertNil(TaskModelResolver.account(for: task(nil), in: [work, elsewhere], relay: false))
        XCTAssertEqual(TaskModelResolver.account(for: task(nil), in: [work], relay: false)?.label, "Work")
        XCTAssertEqual(TaskModelResolver.account(for: current, in: [row(nil, "Local")], relay: false)?.label, "Local")
        XCTAssertNil(TaskModelResolver.account(for: task(first, provider: .unknown(first)),
                                               in: [row(first, "Alias", provider: .unknown(second))], relay: true))
    }

    func testLeaseHintNeedsOneMatchingSessionProviderAndHarness() {
        let first = "caf\u{e9}", second = "cafe\u{301}"
        var task = TaskRecord(id: "review", prompt: "Review", title: "Review", provider: .claude, cwd: "/fixture",
                              project: "fixture", rexSession: "fixture", accountId: first, sessionId: first,
                              state: .working, headline: "", createdAtSecs: 1, updatedAtSecs: 2, hostId: first)
        func lease(_ host: String, session: String? = nil, account: String? = nil, provider: ProviderKind = .claude) -> Lease {
            Lease(token: 1, sessionId: session ?? first, hostId: host, accountId: account ?? first,
                  provider: provider, tier: .frontier, acquiredAtSecs: 1, expiresAtSecs: 30)
        }
        let exact = lease(first)
        for rows in [[lease(second)], [lease(first, session: second)], [lease(first, account: second)],
                     [lease(first, provider: .codex)], [exact, exact]] {
            XCTAssertEqual(TaskModelResolver.resolve(task: task, leases: rows, relay: true).weight, .standard)
        }
        XCTAssertEqual(TaskModelResolver.resolve(task: task, leases: [lease(second), exact], relay: true).weight, .heavy)
        task.hostId = nil
        XCTAssertEqual(TaskModelResolver.resolve(task: task, leases: [exact], relay: true).weight, .standard)
        XCTAssertEqual(TaskModelResolver.resolve(task: task, leases: [exact]).weight, .heavy)
    }

    // spec[verify ui.model.families]
    func testModelLabelsSeparateTheRequestedFamilyFromTheReportedModel() throws {
        func session(_ choice: String = "astra", order: [String]? = nil, provider: ProviderKind = .codex,
                     tier: ModelTier? = nil, model: String? = nil, origin: TaskOrigin? = nil) -> TaskRecord {
            TaskRecord(id: "one", prompt: "Compare Opus with Sol", title: "Comparison", provider: provider,
                       cwd: "/tmp", project: "demo", rexSession: "demo", sessionId: "session", state: .working,
                       headline: "Reading a Sonnet guide", createdAtSecs: 1, updatedAtSecs: 1, hostId: "studio",
                       tier: tier, model: model, origin: origin, facets: ["vapor.routing": .object([
                           "work_class": "routine", "choice": .string(choice),
                           "family_order": .array((order ?? [choice]).map(JSONValue.string)),
                       ])])
        }
        for (group, weight) in [(SessionModelChoice.frontier, ModelWeight.heavy), (.standard, .standard), (.light, .light)] {
            for family in group.children {
                let row = session(family.rawValue, provider: try XCTUnwrap(family.provider))
                let model = TaskModelResolver.resolve(task: row)
                XCTAssertEqual(model.shortLabel, "Requested \(family.label)")
                XCTAssertEqual(model.weight, weight, family.label)
            }
        }
        XCTAssertEqual(TaskModelResolver.resolve(task: session(tier: .frontier)).shortLabel, "Requested Astra")
        XCTAssertEqual(TaskModelResolver.resolve(task: session(model: "gpt-6.3-astra")).shortLabel, "Astra")
        XCTAssertEqual(TaskModelResolver.resolve(task: session(model: "gpt-6.3-sol")).shortLabel, "Sol")
        let lease = Lease(token: 1, sessionId: "session", hostId: "studio", accountId: "work",
                          provider: .codex, tier: .standard, acquiredAtSecs: 1, expiresAtSecs: 9)
        XCTAssertEqual(TaskModelResolver.resolve(task: session(), leases: [lease]).shortLabel, "Standard")

        var incomplete = session()
        incomplete.facets["vapor.routing"] = .object(["choice": "astra"])
        var legacy = session(tier: .standard)
        legacy.facets = [:]
        for row in [legacy, incomplete, session(order: []), session(order: ["sol"]), session(order: ["astra", "sol"]),
                    session("unknown"), session("frontier", order: ["astra"]), session(provider: .claude),
                    session(tier: .standard), session(model: "other"), session(origin: .terminal)] {
            XCTAssertEqual(TaskModelResolver.resolve(task: row).shortLabel, "Standard")
        }
    }

    func testTaskModelResolverWeightsAndFamilies() {
        let now: UInt64 = 1_765_001_000
        let opusTask = TaskRecord(
            id: "t1",
            prompt: "refactor",
            title: "refactor",
            provider: .claude,
            cwd: "/tmp",
            project: "vapor",
            rexSession: "vapor",
            state: .working,
            headline: "",
            createdAtSecs: now,
            updatedAtSecs: now,
            tier: .frontier,
            model: "claude-opus-4-6"
        )
        let opusDesc = TaskModelResolver.resolve(task: opusTask)
        XCTAssertEqual(opusDesc.weight, .heavy)
        XCTAssertEqual(opusDesc.shortLabel, "Opus")
        XCTAssertEqual(opusDesc.weight.filledBars, 3)

        let sonnetTask = TaskRecord(
            id: "t2",
            prompt: "lint",
            title: "lint",
            provider: .claude,
            cwd: "/tmp",
            project: "vapor",
            rexSession: "vapor",
            state: .working,
            headline: "",
            createdAtSecs: now,
            updatedAtSecs: now,
            tier: .standard,
            model: "claude-sonnet-4-6"
        )
        let sonnetDesc = TaskModelResolver.resolve(task: sonnetTask)
        XCTAssertEqual(sonnetDesc.weight, .standard)
        XCTAssertEqual(sonnetDesc.shortLabel, "Sonnet")
        XCTAssertEqual(sonnetDesc.weight.filledBars, 2)

        let flashTask = TaskRecord(
            id: "t3",
            prompt: "docs",
            title: "docs",
            provider: .antigravity,
            cwd: "/tmp",
            project: "vapor",
            rexSession: "vapor",
            state: .working,
            headline: "",
            createdAtSecs: now,
            updatedAtSecs: now,
            tier: .hydrogen,
            model: "gemini-2.5-flash"
        )
        let flashDesc = TaskModelResolver.resolve(task: flashTask)
        XCTAssertEqual(flashDesc.weight, .light)
        XCTAssertEqual(flashDesc.shortLabel, "Flash")
        XCTAssertEqual(flashDesc.weight.filledBars, 1)

        // Fallback to Lease.tier when task.model / task.tier are nil
        let leasedTask = TaskRecord(
            id: "t4",
            prompt: "audit router",
            title: "audit-router",
            provider: .codex,
            cwd: "/tmp",
            project: "vapor",
            rexSession: "vapor",
            sessionId: "sess-99",
            state: .working,
            headline: "",
            createdAtSecs: now,
            updatedAtSecs: now
        )
        let lease = Lease(
            token: 1,
            sessionId: "sess-99",
            hostId: "h1",
            accountId: "codex:team",
            provider: .codex,
            tier: .frontier,
            acquiredAtSecs: now - 10,
            expiresAtSecs: now + 290
        )
        let leasedDesc = TaskModelResolver.resolve(task: leasedTask, leases: [lease])
        XCTAssertEqual(leasedDesc.weight, .heavy)
        XCTAssertEqual(leasedDesc.shortLabel, "Frontier")
    }
}
