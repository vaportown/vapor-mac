// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore

final class WireContractTests: XCTestCase {
    func testIconTileWithoutDownloadedBytesKeepsItsGlyphAccentAndComposedChild() throws {
        let wire = try JSONDecoder().decode(JSONValue.self, from: Data(#"""
        {"kind":"icon_tile","fallback_glyph":"◇","accent_hex":"#987654","size_pt":18,
         "child":{"kind":"stack","axis":"horizontal","gap_pt":2,"children":[{"kind":"badge_pill","label":"owner"},{"kind":"default_slot"}]}}
        """#.utf8))
        let node = try XCTUnwrap(VaporAppCoreBridge.nativeSlot(wire, task: nil))
        XCTAssertEqual(node, .iconTile(
            sha256: "", sizePt: 18, fallbackGlyph: "◇", accentHex: "#987654",
            child: .stack(axis: .horizontal, spacingPt: 2, children: [.badgePill(text: "owner"), .defaultSlot])
        ))
        XCTAssertTrue(node.containsDefaultSlot)
    }

    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    func testVaporMacVersionConstants() {
        XCTAssertEqual(VaporMacVersion.current.split(separator: ".").compactMap { Int($0) }.count, 3)
        XCTAssertNotNil(Int(VaporMacVersion.buildNumber))
        XCTAssertEqual(
            VaporMacVersion.sparklePublicKey,
            "q3Sn8WkrC5wZWxnaTYiCt/EMw2ioJXjHJ+vm21jgf2Q="
        )
    }

    func testSlotWireBudgetsApplyToTheWholeTree() throws {
        let badge: JSONValue = .object(["kind": .string("badge_pill"), "label": .string("A")])
        func stack(_ children: [JSONValue]) -> JSONValue { .object(["kind": .string("stack"), "axis": .string("horizontal"), "children": .array(children)]) }
        XCTAssertNotNil(VaporAppCoreBridge.nativeSlot(stack([badge]), task: nil))
        var nested = badge
        for _ in 0..<24 { nested = stack([nested]) }
        XCTAssertNil(VaporAppCoreBridge.nativeSlot(nested, task: nil))
        XCTAssertNil(VaporAppCoreBridge.nativeSlot(stack(Array(repeating: badge, count: 256)), task: nil))
        let cmd: JSONValue = .object(["op": .string("clear"), "color_hex": .string("#ffffff")])
        func canvas(_ count: Int) -> JSONValue {
            .object(["kind": .string("canvas2_d"), "commands": .array(Array(repeating: cmd, count: count))])
        }
        XCTAssertNil(VaporAppCoreBridge.nativeSlot(stack([canvas(1024), canvas(1025)]), task: nil))
        XCTAssertNil(VaporAppCoreBridge.nativeSlot(.object(["kind": .string("canvas2_d"), "width": .double(.infinity)]), task: nil))
        XCTAssertNil(VaporAppCoreBridge.nativeSlot(.object(["kind": .string("badge_pill"), "label": .string(String(repeating: "a", count: 16385))]), task: nil))
    }

    func testSixSlotProviderPaletteSeparation() {
        XCTAssertEqual(ProviderPaletteSlot.allCases.count, 6)
        XCTAssertEqual(ProviderPaletteSlot.slot(for: .claude), .slot1Claude)
        XCTAssertEqual(ProviderPaletteSlot.slot(for: .codex), .slot2Codex)
        XCTAssertEqual(ProviderPaletteSlot.slot(for: .antigravity), .slot3Antigravity)

        let activeSlots: Set<ProviderPaletteSlot> = [
            ProviderPaletteSlot.slot(for: .claude),
            ProviderPaletteSlot.slot(for: .codex),
            ProviderPaletteSlot.slot(for: .antigravity),
        ]
        XCTAssertEqual(activeSlots.count, 3)

        // Known and arbitrary future providers must land in the 3 reserved slots (4, 5, 6), never colliding with 1..3.
        for future in ["gemini", "kimi", "deepseek", "grok", "mistral", "future-agent-x", "future-agent-y"] {
            let slot = ProviderPaletteSlot.slot(for: .unknown(future))
            XCTAssertTrue(slot.isReservedFutureSlot, "Expected reserved slot for \(future), got \(slot)")
            XCTAssertFalse(activeSlots.contains(slot))
        }
        XCTAssertEqual(ProviderPaletteSlot.slot(for: .unknown("gemini")), .slot4ReservedA)
        XCTAssertEqual(ProviderPaletteSlot.slot(for: .unknown("kimi")), .slot5ReservedB)
        XCTAssertEqual(ProviderPaletteSlot.slot(for: .unknown("deepseek")), .slot6ReservedC)
    }

    func testHealthResponseDecoding() throws {
        let json = """
        {
          "status": "ok",
          "version": "0.1.0"
        }
        """
        let resp = try decoder.decode(HealthResponse.self, from: Data(json.utf8))
        XCTAssertEqual(resp, HealthResponse(status: "ok", version: "0.1.0"))
    }

    func testAccountReadinessAllFourVariantsAndForwardCompat() throws {
        let ready = try decoder.decode(AccountReadiness.self, from: Data("\"ready\"".utf8))
        XCTAssertEqual(ready, .ready)
        XCTAssertTrue(ready.isReady)
        XCTAssertFalse(ready.needsAttention)

        let signedOut = try decoder.decode(AccountReadiness.self, from: Data("\"signed_out\"".utf8))
        XCTAssertEqual(signedOut, .signedOut)
        XCTAssertTrue(signedOut.isSignedOut)
        XCTAssertTrue(signedOut.needsAttention)

        let limitedJson = """
        {
          "limited": {
            "resets_at_secs": 1765010000,
            "reason": "5h rate limit reached"
          }
        }
        """
        let limited = try decoder.decode(AccountReadiness.self, from: Data(limitedJson.utf8))
        XCTAssertEqual(limited, .limited(resetsAtSecs: 1765010000, reason: "5h rate limit reached"))
        XCTAssertTrue(limited.isLimited)
        XCTAssertTrue(limited.needsAttention)

        let limitedNullResetJson = """
        {
          "limited": {
            "resets_at_secs": null,
            "reason": "quota exhausted"
          }
        }
        """
        let limitedNull = try decoder.decode(AccountReadiness.self, from: Data(limitedNullResetJson.utf8))
        XCTAssertEqual(limitedNull, .limited(resetsAtSecs: nil, reason: "quota exhausted"))

        let heldJson = """
        {
          "held": {
            "reason": "held by operator"
          }
        }
        """
        let held = try decoder.decode(AccountReadiness.self, from: Data(heldJson.utf8))
        XCTAssertEqual(held, .held(reason: "held by operator"))
        XCTAssertTrue(held.isHeld)
        XCTAssertFalse(held.needsAttention)

        // Forward compatibility: unknown string tag and unknown object tag
        let unknownStr = try decoder.decode(AccountReadiness.self, from: Data("\"draining\"".utf8))
        XCTAssertEqual(unknownStr, .unknown("draining"))

        let unknownObj = try decoder.decode(
            AccountReadiness.self,
            from: Data("{\"cooldown\":{\"secs\":30}}".utf8)
        )
        XCTAssertEqual(unknownObj, .unknown("cooldown"))

        // Round-trip encode/decode for all known variants
        for variant in [ready, signedOut, limited, held] {
            let encoded = try encoder.encode(variant)
            let redecoded = try decoder.decode(AccountReadiness.self, from: encoded)
            XCTAssertEqual(redecoded, variant)
        }
    }

    func testProviderKindAndModelTierForwardCompatibility() throws {
        XCTAssertEqual(try decoder.decode(ProviderKind.self, from: Data("\"claude\"".utf8)), .claude)
        XCTAssertEqual(try decoder.decode(ProviderKind.self, from: Data("\"codex\"".utf8)), .codex)
        XCTAssertEqual(try decoder.decode(ProviderKind.self, from: Data("\"antigravity\"".utf8)), .antigravity)
        XCTAssertEqual(try decoder.decode(ProviderKind.self, from: Data("\"gemini_next\"".utf8)), .unknown("gemini_next"))

        XCTAssertEqual(try decoder.decode(ModelTier.self, from: Data("\"frontier\"".utf8)), .frontier)
        XCTAssertEqual(try decoder.decode(ModelTier.self, from: Data("\"standard\"".utf8)), .standard)
        XCTAssertEqual(try decoder.decode(ModelTier.self, from: Data("\"hydrogen\"".utf8)), .hydrogen)
        XCTAssertEqual(try decoder.decode(ModelTier.self, from: Data("\"ultra\"".utf8)), .unknown("ultra"))

        // TaskState forward compatibility & isActive
        let activeStates: [(String, TaskState)] = [
            ("launching", .launching),
            ("working", .working),
            ("waiting", .waiting),
            ("idle", .idle),
        ]
        for (raw, expected) in activeStates {
            let decoded = try decoder.decode(TaskState.self, from: Data("\"\(raw)\"".utf8))
            XCTAssertEqual(decoded, expected)
            XCTAssertTrue(decoded.isActive)
        }
        for (raw, expected) in [("exited", TaskState.exited), ("failed", .failed), ("paused_v2", .unknown("paused_v2"))] {
            let decoded = try decoder.decode(TaskState.self, from: Data("\"\(raw)\"".utf8))
            XCTAssertEqual(decoded, expected)
            XCTAssertFalse(decoded.isActive)
        }
    }

    func testPoolSnapshotAndQuotaWindowPercentUsed() throws {
        let json = """
        {
          "generated_at_secs": 1765000120,
          "accounts": [
            {
              "id": "claude:work",
              "label": "work@example.com",
              "provider": "claude",
              "pinned_host": null,
              "config_dir": "/Users/dev/.config/vapor/profiles/claude/work",
              "readiness": "ready",
              "usage": {
                "observed_at_secs": 1765000100,
                "five_hour": {
                  "used": 3250,
                  "resets_at_secs": 1765014400,
                  "window_secs": 18000
                },
                "weekly": {
                  "used": 5400,
                  "resets_at_secs": 1765500000,
                  "window_secs": 604800
                },
                "groups": [
                  {
                    "name": "claude-opus",
                    "models": ["claude-opus-4-6", "claude-sonnet-4-6"],
                    "five_hour": {
                      "used": 2500,
                      "resets_at_secs": 1765014400,
                      "window_secs": 18000
                    },
                    "weekly": {
                      "used": 4000,
                      "resets_at_secs": 1765500000,
                      "window_secs": 604800
                    }
                  }
                ],
                "earned_reset_available": true
              },
              "active_sessions": 1,
              "active_frontier_sessions": 1,
              "supports_images": true
            }
          ],
          "leases": [
            {
              "token": 7,
              "session_id": "sess-01",
              "host_id": "macbook-pro",
              "account_id": "claude:work",
              "provider": "claude",
              "tier": "frontier",
              "acquired_at_secs": 1765000000,
              "expires_at_secs": 1765000300
            }
          ],
          "metadata": {
            "daemon": "vapord"
          }
        }
        """

        let snapshot = try decoder.decode(PoolSnapshot.self, from: Data(json.utf8))
        XCTAssertEqual(snapshot.generatedAtSecs, 1765000120)
        XCTAssertEqual(snapshot.accounts.count, 1)
        XCTAssertEqual(snapshot.leases.count, 1)
        XCTAssertEqual(snapshot.metadata["daemon"], "vapord")

        let account = snapshot.accounts[0]
        XCTAssertEqual(account.id, "claude:work")
        XCTAssertEqual(account.usage?.fiveHour?.used, 3250)
        XCTAssertEqual(account.usage?.fiveHour?.percentUsed ?? -1, 32.5, accuracy: 0.0001)
        XCTAssertEqual(account.usage?.weekly?.percentUsed ?? -1, 54.0, accuracy: 0.0001)
        XCTAssertEqual(account.usage?.groups.first?.name, "claude-opus")
        XCTAssertEqual(account.usage?.earnedResetAvailable, true)
    }

    func testClaimResetImportAndDeleteResponses() throws {
        let claimJson = """
        {
          "account_id": "codex:team",
          "provider": "codex",
          "status": "restored",
          "reason": "redeemed earned reset credit",
          "claim_url": null,
          "source": "native:codex"
        }
        """
        let claim = try decoder.decode(ClaimResetResponse.self, from: Data(claimJson.utf8))
        XCTAssertEqual(claim.accountId, "codex:team")
        XCTAssertEqual(claim.provider, .codex)
        XCTAssertEqual(claim.status, "restored")
        XCTAssertEqual(claim.reason, "redeemed earned reset credit")
        XCTAssertNil(claim.claimUrl)
        XCTAssertEqual(claim.source, "native:codex")

        let importJson = """
        {
          "imported": [
            {
              "id": "claude:work",
              "label": "work@example.com",
              "provider": "claude",
              "pinned_host": null,
              "config_dir": "/Users/dev/.claude",
              "readiness": "ready",
              "usage": null,
              "active_sessions": 0,
              "active_frontier_sessions": 0,
              "supports_images": true
            }
          ],
          "skipped": ["claude:personal"]
        }
        """
        let imported = try decoder.decode(ImportAccountsResponse.self, from: Data(importJson.utf8))
        XCTAssertEqual(imported.imported.count, 1)
        XCTAssertEqual(imported.skipped, ["claude:personal"])

        let deleteJson = """
        {
          "removed": true,
          "revoked_leases": 2
        }
        """
        let deleted = try decoder.decode(DeleteAccountResponse.self, from: Data(deleteJson.utf8))
        XCTAssertEqual(deleted, DeleteAccountResponse(removed: true, revokedLeases: 2))

        let dismissJson = #"{"dismissed": true}"#
        let dismissed = try decoder.decode(DismissTaskResponse.self, from: Data(dismissJson.utf8))
        XCTAssertEqual(dismissed, DismissTaskResponse(dismissed: true))

        let dispatchReq = DispatchRequest(prompt: "fix lint", project: "vapor", cwd: nil, provider: .claude)
        let encodedReq = try encoder.encode(dispatchReq)
        let decodedReq = try decoder.decode(DispatchRequest.self, from: encodedReq)
        XCTAssertEqual(decodedReq, dispatchReq)
    }

    func testAllPoolEventVariantsDecodeAndRoundTrip() throws {
        let payloads: [(String, (PoolEvent) -> Bool)] = [
            (
                """
                {
                  "type": "snapshot",
                  "generated_at_secs": 1765000120,
                  "accounts": [],
                  "leases": [],
                  "metadata": {"daemon": "vapord"}
                }
                """,
                { if case .snapshot(let s) = $0 { return s.generatedAtSecs == 1765000120 } else { return false } }
            ),
            (
                """
                {
                  "type": "lease_acquired",
                  "token": 7,
                  "session_id": "sess-01",
                  "host_id": "macbook-pro",
                  "account_id": "claude:work",
                  "provider": "claude",
                  "tier": "frontier",
                  "acquired_at_secs": 1765000000,
                  "expires_at_secs": 1765000300
                }
                """,
                { if case .leaseAcquired(let l) = $0 { return l.token == 7 && l.tier == .frontier } else { return false } }
            ),
            (
                """
                {
                  "type": "lease_released",
                  "token": 7,
                  "session_id": "sess-01"
                }
                """,
                { if case .leaseReleased(let token, let sid) = $0 { return token == 7 && sid == "sess-01" } else { return false } }
            ),
            (
                """
                {
                  "type": "account_updated",
                  "id": "claude:personal",
                  "label": "personal@example.com",
                  "provider": "claude",
                  "pinned_host": null,
                  "config_dir": "/Users/dev/.claude",
                  "readiness": {"held": {"reason": "held by operator"}},
                  "usage": null,
                  "active_sessions": 0,
                  "active_frontier_sessions": 0,
                  "supports_images": true
                }
                """,
                { if case .accountUpdated(let a) = $0 { return a.id == "claude:personal" && a.readiness == .held(reason: "held by operator") } else { return false } }
            ),
            (
                """
                {
                  "type": "usage_observed",
                  "account_id": "claude:work",
                  "provider": "claude",
                  "usage": {
                    "observed_at_secs": 1765000100,
                    "five_hour": {"used": 3250, "resets_at_secs": 1765014400, "window_secs": 18000},
                    "weekly": null,
                    "groups": [],
                    "earned_reset_available": false
                  }
                }
                """,
                { if case .usageObserved(let id, let p, let u) = $0 { return id == "claude:work" && p == .claude && u.fiveHour?.used == 3250 } else { return false } }
            ),
            (
                """
                {
                  "type": "session_started",
                  "session_id": "sess-01",
                  "account_id": "claude:work",
                  "provider": "claude",
                  "cwd": "/Users/dev/src/vapor",
                  "started_at_secs": 1765000000
                }
                """,
                { if case .sessionStarted(let sid, let aid, let p, let cwd, let ts) = $0 { return sid == "sess-01" && aid == "claude:work" && p == .claude && cwd == "/Users/dev/src/vapor" && ts == 1765000000 } else { return false } }
            ),
            (
                """
                {
                  "type": "session_ended",
                  "session_id": "sess-01",
                  "account_id": "claude:work",
                  "provider": "claude",
                  "cwd": "/Users/dev/src/vapor",
                  "exit_code": 0,
                  "transcript_path": "/Users/dev/.claude/projects/vapor/sess-01.jsonl",
                  "duration_secs": 120
                }
                """,
                { if case .sessionEnded(let sid, _, _, _, let code, let path, let dur) = $0 { return sid == "sess-01" && code == 0 && path != nil && dur == 120 } else { return false } }
            ),
            (
                """
                {
                  "type": "limit_hit",
                  "session_id": "sess-01",
                  "account_id": "codex:team",
                  "provider": "codex",
                  "reason": "5h rate limit reached"
                }
                """,
                { if case .limitHit(let sid, let aid, let p, let r) = $0 { return sid == "sess-01" && aid == "codex:team" && p == .codex && r == "5h rate limit reached" } else { return false } }
            ),
            (
                """
                {
                  "type": "handoff_committed",
                  "session_id": "sess-01",
                  "swap_epoch": 1,
                  "from_account": "codex:team",
                  "to_account": "claude:work",
                  "to_provider": "claude",
                  "committed_at_secs": 1765000115
                }
                """,
                { if case .handoffCommitted(let r) = $0 { return r.sessionId == "sess-01" && r.swapEpoch == 1 && r.fromAccount == "codex:team" && r.toAccount == "claude:work" && r.reason == nil } else { return false } }
            ),
            (
                """
                {
                  "type": "handoff_committed",
                  "session_id": "sess-01",
                  "swap_epoch": 2,
                  "from_account": "claude:work",
                  "to_account": "codex:team",
                  "to_provider": "codex",
                  "committed_at_secs": 1765000215,
                  "reason": "5h rate limit reached"
                }
                """,
                { if case .handoffCommitted(let r) = $0 { return r.swapEpoch == 2 && r.toProvider == .codex && r.reason == "5h rate limit reached" } else { return false } }
            ),
            (
                """
                {
                  "type": "reset_eligible",
                  "account_id": "claude:work",
                  "provider": "claude",
                  "claim_url": "https://claude.ai/settings/usage"
                }
                """,
                { if case .resetEligible(let aid, let p, let url) = $0 { return aid == "claude:work" && p == .claude && url == "https://claude.ai/settings/usage" } else { return false } }
            ),
            (
                """
                {
                  "type": "task_updated",
                  "id": "task-01",
                  "prompt": "@vapor fix ci lint failure in http router",
                  "title": "fix-ci-lint",
                  "provider": "claude",
                  "cwd": "/Users/dev/src/vapor",
                  "project": "vapor",
                  "rex_session": "vapor",
                  "rex_window": "ci",
                  "rex_block": "blk-42",
                  "account_id": "claude:work",
                  "session_id": "sess-01",
                  "pid": 4242,
                  "state": "working",
                  "headline": "Running on claude:work",
                  "created_at_secs": 1765000000,
                  "updated_at_secs": 1765000120
                }
                """,
                { if case .taskUpdated(let t) = $0 { return t.id == "task-01" && t.state == .working && t.pid == 4242 } else { return false } }
            ),
            (
                """
                {
                  "type": "task_removed",
                  "task_id": "task-01"
                }
                """,
                { if case .taskRemoved(let tid) = $0 { return tid == "task-01" } else { return false } }
            ),
            (
                """
                {
                  "type": "future_plugin_event_v2",
                  "arbitrary_payload": {"nested": [1, 2, 3]}
                }
                """,
                { if case .unknown(let name) = $0 { return name == "future_plugin_event_v2" } else { return false } }
            ),
        ]

        for (index, (json, check)) in payloads.enumerated() {
            let decoded = try decoder.decode(PoolEvent.self, from: Data(json.utf8))
            XCTAssertTrue(check(decoded), "Variant at index \(index) failed check: \(decoded)")

            let reencoded = try encoder.encode(decoded)
            let roundTripped = try decoder.decode(PoolEvent.self, from: reencoded)
            XCTAssertEqual(roundTripped, decoded, "Round-trip mismatch at index \(index)")
        }
    }

    func testCanonicalRustGoldenV1Fixture() throws {
        struct GoldenV1Fixture: Decodable {
            let healthResponse: HealthResponse
            let poolSnapshot: PoolSnapshot
            let claimResetResponse: ClaimResetResponse
            let importAccountsResponse: ImportAccountsResponse
            let taskRecord: TaskRecord
            let dispatchResponse: DispatchResponse
            let focusTaskResponse: FocusTaskResponse
            let projectInfo: ProjectInfo
            let poolEvents: [String: PoolEvent]
            let renamedTaskRecord: TaskRecord
            let renameTaskRequest: RenameTaskRequest
            let unpinTaskRequest: RenameTaskRequest
            let pluginInfos: [PluginInfo]

            enum CodingKeys: String, CodingKey {
                case healthResponse = "health_response"
                case poolSnapshot = "pool_snapshot"
                case claimResetResponse = "claim_reset_response"
                case importAccountsResponse = "import_accounts_response"
                case taskRecord = "task_record"
                case dispatchResponse = "dispatch_response"
                case focusTaskResponse = "focus_task_response"
                case projectInfo = "project_info"
                case poolEvents = "pool_events"
                case renamedTaskRecord = "renamed_task_record"
                case renameTaskRequest = "rename_task_request"
                case unpinTaskRequest = "unpin_task_request"
                case pluginInfos = "plugin_infos"
            }
        }

        let fixtureURL = try XCTUnwrap(
            Bundle.module.url(forResource: "v1", withExtension: "json", subdirectory: "Fixtures"),
            "Missing Fixtures/v1.json in VaporMacCoreTests bundle"
        )
        let data = try Data(contentsOf: fixtureURL)
        let fixture = try decoder.decode(GoldenV1Fixture.self, from: data)

        // 1. health_response
        XCTAssertEqual(fixture.healthResponse, HealthResponse(status: "ok", version: "0.1.0"))

        // 2. pool_snapshot
        let snap = fixture.poolSnapshot
        XCTAssertEqual(snap.generatedAtSecs, 1765000120)
        XCTAssertEqual(snap.metadata, ["daemon": "vapord"])
        XCTAssertEqual(snap.accounts.count, 4)

        let claudeWork = snap.accounts[0]
        XCTAssertEqual(claudeWork.id, "claude:work")
        XCTAssertEqual(claudeWork.label, "work@example.com")
        XCTAssertEqual(claudeWork.provider, .claude)
        XCTAssertNil(claudeWork.pinnedHost)
        XCTAssertEqual(claudeWork.configDir, "/Users/dev/.config/vapor/profiles/claude/work")
        XCTAssertEqual(claudeWork.readiness, .ready)
        XCTAssertEqual(claudeWork.activeSessions, 1)
        XCTAssertEqual(claudeWork.activeFrontierSessions, 1)
        XCTAssertTrue(claudeWork.supportsImages)
        let workUsage = try XCTUnwrap(claudeWork.usage)
        XCTAssertEqual(workUsage.observedAtSecs, 1765000100)
        XCTAssertEqual(workUsage.fiveHour, QuotaWindow(used: 3250, resetsAtSecs: 1765014400, windowSecs: 18000))
        XCTAssertEqual(workUsage.weekly, QuotaWindow(used: 5400, resetsAtSecs: 1765500000, windowSecs: 604800))
        XCTAssertEqual(workUsage.groups.count, 1)
        XCTAssertEqual(workUsage.groups[0].name, "claude-opus")
        XCTAssertEqual(workUsage.groups[0].models, ["claude-opus-4-6", "claude-sonnet-4-6"])
        XCTAssertEqual(workUsage.groups[0].fiveHour, QuotaWindow(used: 2500, resetsAtSecs: 1765014400, windowSecs: 18000))
        XCTAssertEqual(workUsage.groups[0].weekly, QuotaWindow(used: 4000, resetsAtSecs: 1765500000, windowSecs: 604800))
        XCTAssertTrue(workUsage.earnedResetAvailable)

        let codexTeam = snap.accounts[1]
        XCTAssertEqual(codexTeam.id, "codex:team")
        XCTAssertEqual(codexTeam.label, "team@example.com")
        XCTAssertEqual(codexTeam.provider, .codex)
        XCTAssertNil(codexTeam.pinnedHost)
        XCTAssertEqual(codexTeam.configDir, "/Users/dev/.codex")
        XCTAssertEqual(codexTeam.readiness, .limited(resetsAtSecs: 1765010000, reason: "5h rate limit reached"))
        XCTAssertEqual(codexTeam.activeSessions, 0)
        XCTAssertEqual(codexTeam.activeFrontierSessions, 0)
        XCTAssertTrue(codexTeam.supportsImages)
        let codexUsage = try XCTUnwrap(codexTeam.usage)
        XCTAssertEqual(codexUsage.observedAtSecs, 1765000050)
        XCTAssertEqual(codexUsage.fiveHour, QuotaWindow(used: 10000, resetsAtSecs: 1765010000, windowSecs: 18000))
        XCTAssertNil(codexUsage.weekly)
        XCTAssertTrue(codexUsage.groups.isEmpty)
        XCTAssertFalse(codexUsage.earnedResetAvailable)

        let claudePersonal = snap.accounts[2]
        XCTAssertEqual(claudePersonal.id, "claude:personal")
        XCTAssertEqual(claudePersonal.label, "personal@example.com")
        XCTAssertEqual(claudePersonal.provider, .claude)
        XCTAssertNil(claudePersonal.pinnedHost)
        XCTAssertEqual(claudePersonal.configDir, "/Users/dev/.claude")
        XCTAssertEqual(claudePersonal.readiness, .held(reason: "held by operator"))
        XCTAssertNil(claudePersonal.usage)
        XCTAssertEqual(claudePersonal.activeSessions, 0)
        XCTAssertEqual(claudePersonal.activeFrontierSessions, 0)
        XCTAssertTrue(claudePersonal.supportsImages)

        let antigravityLocal = snap.accounts[3]
        XCTAssertEqual(antigravityLocal.id, "antigravity:local")
        XCTAssertEqual(antigravityLocal.label, "Antigravity (local)")
        XCTAssertEqual(antigravityLocal.provider, .antigravity)
        XCTAssertEqual(antigravityLocal.pinnedHost, "macbook-pro")
        XCTAssertEqual(antigravityLocal.configDir, "/Users/dev/.gemini/antigravity-cli")
        XCTAssertEqual(antigravityLocal.readiness, .signedOut)
        XCTAssertNil(antigravityLocal.usage)
        XCTAssertEqual(antigravityLocal.activeSessions, 0)
        XCTAssertEqual(antigravityLocal.activeFrontierSessions, 0)
        XCTAssertFalse(antigravityLocal.supportsImages)

        XCTAssertEqual(snap.leases.count, 1)
        let lease = snap.leases[0]
        XCTAssertEqual(lease.token, 7)
        XCTAssertEqual(lease.sessionId, "sess-01")
        XCTAssertEqual(lease.hostId, "macbook-pro")
        XCTAssertEqual(lease.accountId, "claude:work")
        XCTAssertEqual(lease.provider, .claude)
        XCTAssertEqual(lease.tier, .frontier)
        XCTAssertEqual(lease.acquiredAtSecs, 1765000000)
        XCTAssertEqual(lease.expiresAtSecs, 1765000300)

        // 3. claim_reset_response
        let claim = fixture.claimResetResponse
        XCTAssertEqual(claim.accountId, "codex:team")
        XCTAssertEqual(claim.provider, .codex)
        XCTAssertEqual(claim.status, "restored")
        XCTAssertEqual(claim.reason, "redeemed earned reset credit")
        XCTAssertNil(claim.claimUrl)
        XCTAssertEqual(claim.source, "native:codex")

        // 4. import_accounts_response
        let imported = fixture.importAccountsResponse
        XCTAssertEqual(imported.imported, [claudeWork])
        XCTAssertEqual(imported.skipped, ["claude:personal"])

        // 5. task_record, dispatch_response, focus_task_response, project_info
        let expectedTask = TaskRecord(
            id: "task-01",
            prompt: "@vapor fix ci lint failure in http router",
            title: "fix-ci-lint",
            provider: .claude,
            cwd: "/Users/dev/src/vapor",
            project: "vapor",
            rexSession: "vapor",
            rexWindow: "ci",
            rexBlock: "blk-42",
            accountId: "claude:work",
            sessionId: "sess-01",
            pid: 4242,
            state: .working,
            headline: "Running on claude:work",
            createdAtSecs: 1765000000,
            updatedAtSecs: 1765000120
        )
        XCTAssertEqual(fixture.taskRecord, expectedTask)
        XCTAssertEqual(fixture.dispatchResponse, DispatchResponse(task: expectedTask))
        XCTAssertEqual(
            fixture.focusTaskResponse,
            FocusTaskResponse(
                focusedBlock: true,
                needsAppActivate: false,
                rexSession: "vapor",
                rexWindow: "ci",
                rexBlock: "blk-42",
                rexSessionLabel: "vapor"
            )
        )
        XCTAssertEqual(
            fixture.projectInfo,
            ProjectInfo(name: "vapor", path: "/Users/dev/src/vapor", activeRexSession: true)
        )

        // 6. All 15 pool_events entries
        XCTAssertEqual(fixture.poolEvents.count, 15)
        XCTAssertEqual(
            fixture.poolEvents["approval_updated"],
            .approvalUpdated(ApprovalRecord(
                approvalId: "sess-01/1",
                sessionId: "sess-01",
                provider: .claude,
                accountId: "claude:work",
                kind: .command,
                summary: "cargo test --workspace",
                clientReason: "Run the tests after the lint fix",
                cwd: "/Users/dev/src/vapor",
                state: .approved,
                judge: ApprovalJudge(provider: .claude, model: "opus", accountId: "claude:home"),
                rationale: "Running the tests is part of the lint fix the person asked for.",
                requestedAtSecs: 1765000116,
                decidedAtSecs: 1765000119
            ))
        )
        // Wrapper-to-daemon host-local reports: the daemon folds them into `task_updated`
        // and never broadcasts them, so the app only needs to tolerate them.
        XCTAssertEqual(fixture.poolEvents["session_status"], .unknown("session_status"))
        XCTAssertEqual(fixture.poolEvents["session_title"], .unknown("session_title"))

        XCTAssertEqual(fixture.poolEvents["account_updated"], .accountUpdated(claudePersonal))
        XCTAssertEqual(
            fixture.poolEvents["handoff_committed"],
            .handoffCommitted(
                HandoffReceipt(
                    sessionId: "sess-01",
                    swapEpoch: 1,
                    fromAccount: "codex:team",
                    toAccount: "claude:work",
                    toProvider: .claude,
                    committedAtSecs: 1765000115
                )
            )
        )
        XCTAssertEqual(fixture.poolEvents["lease_acquired"], .leaseAcquired(lease))
        XCTAssertEqual(
            fixture.poolEvents["lease_released"],
            .leaseReleased(token: 7, sessionId: "sess-01")
        )
        XCTAssertEqual(
            fixture.poolEvents["limit_hit"],
            .limitHit(
                sessionId: "sess-01",
                accountId: "codex:team",
                provider: .codex,
                reason: "5h rate limit reached"
            )
        )
        XCTAssertEqual(
            fixture.poolEvents["reset_eligible"],
            .resetEligible(
                accountId: "claude:work",
                provider: .claude,
                claimUrl: "https://claude.ai/settings/usage"
            )
        )
        XCTAssertEqual(
            fixture.poolEvents["session_ended"],
            .sessionEnded(
                sessionId: "sess-01",
                accountId: "claude:work",
                provider: .claude,
                cwd: "/Users/dev/src/vapor",
                exitCode: 0,
                transcriptPath: "/Users/dev/.claude/projects/vapor/sess-01.jsonl",
                durationSecs: 120
            )
        )
        XCTAssertEqual(
            fixture.poolEvents["session_started"],
            .sessionStarted(
                sessionId: "sess-01",
                accountId: "claude:work",
                provider: .claude,
                cwd: "/Users/dev/src/vapor",
                startedAtSecs: 1765000000
            )
        )
        XCTAssertEqual(fixture.poolEvents["snapshot"], .snapshot(snap))
        XCTAssertEqual(fixture.poolEvents["task_removed"], .taskRemoved(taskId: "task-01"))
        XCTAssertEqual(fixture.poolEvents["task_updated"], .taskUpdated(expectedTask))
        XCTAssertEqual(
            fixture.poolEvents["usage_observed"],
            .usageObserved(accountId: "claude:work", provider: .claude, usage: workUsage)
        )

        // 7. 0.5.0 rename and plugin_infos wire contracts
        XCTAssertEqual(fixture.renamedTaskRecord.title, "Router lint cleanup")
        XCTAssertEqual(fixture.renamedTaskRecord.titlePinned, true)
        XCTAssertTrue(fixture.renamedTaskRecord.hasPinnedTitle)
        XCTAssertEqual(fixture.renameTaskRequest, RenameTaskRequest(title: "Router lint cleanup"))
        XCTAssertEqual(fixture.unpinTaskRequest, RenameTaskRequest(title: nil))
        XCTAssertEqual(
            fixture.pluginInfos,
            [
                PluginInfo(
                    name: "builtin:session-namer",
                    mode: "builtin",
                    events: [],
                    capabilities: ["name_task"],
                    command: [],
                    manifestPath: "",
                    enabled: true,
                    builtin: true
                ),
                PluginInfo(
                    name: "notify",
                    mode: "hook",
                    events: ["task_lifecycle"],
                    capabilities: [],
                    command: ["./notify.sh"],
                    manifestPath: "/Users/dev/.config/vapor/plugins/notify/plugin.toml",
                    enabled: true,
                    lastError: "plugin 'notify' exited with exit status: 1",
                    lastRunSecs: 1765000130
                ),
            ]
        )
        XCTAssertEqual(fixture.pluginInfos[0].displayName, "session-namer")
        XCTAssertTrue(fixture.pluginInfos[0].isBuiltin)
        XCTAssertEqual(fixture.pluginInfos[1].displayName, "notify")
        XCTAssertFalse(fixture.pluginInfos[1].isBuiltin)
    }

    // MARK: - Vapor Browser Wire Models

    func testBrowserHealthTabsProfilesAndRPCEnvelopeDecoding() throws {
        let healthJson = """
        {
          "status": "ok",
          "version": "0.1.0"
        }
        """
        let health = try decoder.decode(BrowserHealthResponse.self, from: Data(healthJson.utf8))
        XCTAssertEqual(health, BrowserHealthResponse(status: "ok", version: "0.1.0"))

        let tabsEnvelopeJson = """
        {
          "ok": true,
          "data": [
            {
              "tabId": "tab-1",
              "profile": "default",
              "url": "https://www.github.com/vaportown/vapor-mac",
              "title": "vaportown/vapor-mac",
              "epoch": 3
            },
            {
              "tabId": "tab-2",
              "profile": "work",
              "url": "https://docs.vapor.town/guide",
              "title": "",
              "epoch": 1
            },
            {
              "tabId": "tab-3",
              "profile": "ephemeral",
              "url": "",
              "title": "",
              "epoch": 0
            }
          ]
        }
        """
        let tabsEnvelope = try decoder.decode(
            BrowserRPCEnvelope<[BrowserTab]>.self,
            from: Data(tabsEnvelopeJson.utf8)
        )
        XCTAssertTrue(tabsEnvelope.ok)
        XCTAssertNil(tabsEnvelope.error)
        XCTAssertEqual(tabsEnvelope.data?.count, 3)
        XCTAssertEqual(tabsEnvelope.data?[0].id, "tab-1")
        XCTAssertEqual(tabsEnvelope.data?[0].displayHost, "github.com")
        XCTAssertEqual(tabsEnvelope.data?[1].displayHost, "docs.vapor.town")
        XCTAssertEqual(tabsEnvelope.data?[2].displayHost, "about:blank")

        let profilesEnvelopeJson = """
        {
          "ok": true,
          "data": {
            "persistedStoreCount": 2,
            "profiles": [
              {
                "profile": "default",
                "storeId": "11111111-1111-1111-1111-111111111111",
                "openTabs": 1,
                "persisted": true
              },
              {
                "profile": "work",
                "storeId": "22222222-2222-2222-2222-222222222222",
                "openTabs": 2,
                "persisted": true
              }
            ]
          }
        }
        """
        let profilesEnvelope = try decoder.decode(
            BrowserRPCEnvelope<BrowserProfilesPayload>.self,
            from: Data(profilesEnvelopeJson.utf8)
        )
        XCTAssertTrue(profilesEnvelope.ok)
        XCTAssertEqual(profilesEnvelope.data?.persistedStoreCount, 2)
        XCTAssertEqual(profilesEnvelope.data?.profiles.map(\.id), ["default", "work"])
        XCTAssertEqual(profilesEnvelope.data?.profiles.first?.openTabs, 1)

        let errorEnvelopeJson = """
        {
          "ok": false,
          "error": "Tab not found"
        }
        """
        let errorEnvelope = try decoder.decode(
            BrowserRPCEnvelope<[BrowserTab]>.self,
            from: Data(errorEnvelopeJson.utf8)
        )
        XCTAssertFalse(errorEnvelope.ok)
        XCTAssertNil(errorEnvelope.data)
        XCTAssertEqual(errorEnvelope.error, "Tab not found")
    }

    func testEventOriginReadsTheRelayHostStamp() {
        XCTAssertEqual(PoolEventOrigin.hostId(in: Data(#"{"type":"task_removed","task_id":"t1","host_id":"host_a"}"#.utf8)), "host_a")
        XCTAssertNil(PoolEventOrigin.hostId(in: Data(#"{"type":"task_removed","task_id":"t1"}"#.utf8)))
        XCTAssertNil(PoolEventOrigin.hostId(in: Data("not json".utf8)))
    }
}
