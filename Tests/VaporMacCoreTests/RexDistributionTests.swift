// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import XCTest
@testable import VaporMacCore
#if canImport(CryptoKit)
import CryptoKit
#endif

final class RexDistributionTests: XCTestCase {
    private let sequoia = OperatingSystemVersion(majorVersion: 15, minorVersion: 0, patchVersion: 0)

    func testReadsSuperlogicalsStableFeed() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "rex-stable-appcast", withExtension: "xml",
                                                   subdirectory: "Fixtures"))
        let releases = RexAppcast.releases(in: try Data(contentsOf: url))
        let release = try XCTUnwrap(releases.first)
        XCTAssertEqual(release.shortVersion, "1.0.0")
        XCTAssertEqual(release.build, 2275)
        XCTAssertEqual(release.length, 51_285_022)
        XCTAssertEqual(release.minimumSystemVersion, "15.0")
        XCTAssertEqual(release.hardwareRequirements, "arm64")
        XCTAssertTrue(RexDistribution.isAllowed(release.url))
        XCTAssertEqual(release.sizeLabel, "49 MB")
        XCTAssertEqual(RexAppcast.newestInstallable(releases, os: sequoia, isArm64: true), release)
    }

    func testPicksTheNewestReleaseThisMacCanRunFromSuperlogical() {
        func item(_ build: Int, host: String = "blob.superlogical.com", os: String = "15.0") -> String {
            """
            <item><sparkle:version>\(build)</sparkle:version><sparkle:shortVersionString>1.\(build)</sparkle:shortVersionString>
            <sparkle:minimumSystemVersion>\(os)</sparkle:minimumSystemVersion><sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>
            <enclosure url="https://\(host)/Rex-\(build).dmg" length="10" sparkle:edSignature="c2ln"/></item>
            """
        }
        let feed = #"<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>"#
            + item(1) + item(3, host: "evil.example") + item(2) + item(4, os: "16.1") + "</channel></rss>"
        let releases = RexAppcast.releases(in: Data(feed.utf8))
        XCTAssertEqual(releases.map(\.build), [4, 3, 2, 1])
        XCTAssertEqual(RexAppcast.newestInstallable(releases, os: sequoia, isArm64: true)?.build, 2)
        XCTAssertEqual(RexAppcast.newestInstallable(
            releases, os: OperatingSystemVersion(majorVersion: 16, minorVersion: 2, patchVersion: 0), isArm64: true)?.build, 4)
        XCTAssertNil(RexAppcast.newestInstallable(releases, os: sequoia, isArm64: false))
        XCTAssertNil(RexAppcast.newestInstallable(
            releases, os: OperatingSystemVersion(majorVersion: 14, minorVersion: 7, patchVersion: 0), isArm64: true))
        XCTAssertEqual(RexAppcast.releases(in: Data("not xml".utf8)), [])
    }

    func testTakesTheFullImageNotADeltaPatch() {
        let feed = """
            <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><item>
            <sparkle:version>9</sparkle:version><sparkle:shortVersionString>1.9</sparkle:shortVersionString>
            <enclosure url="https://blob.superlogical.com/Rex-9.dmg" length="100" sparkle:edSignature="ZnVsbA=="/>
            <sparkle:deltas>
            <enclosure url="https://blob.superlogical.com/Rex9-8.delta" sparkle:deltaFrom="8" length="7" sparkle:edSignature="ZGVsdGE="/>
            </sparkle:deltas>
            </item></channel></rss>
            """
        let release = RexAppcast.releases(in: Data(feed.utf8)).first
        XCTAssertEqual(release?.url.lastPathComponent, "Rex-9.dmg")
        XCTAssertEqual(release?.length, 100)
    }

    #if canImport(CryptoKit)
    func testAcceptsOnlyTheSignedBytes() throws {
        let key = Curve25519.Signing.PrivateKey()
        let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
        let archive = Data("rex disk image".utf8)
        let release = RexRelease(shortVersion: "1.0.0", build: 1, url: URL(string: "https://dl.superlogical.com/Rex.dmg")!,
                                 length: archive.count,
                                 edSignature: try key.signature(for: archive).base64EncodedString())
        XCTAssertNoThrow(try RexAppcast.verify(archive, release: release, publicKey: publicKey))

        var tampered = archive
        tampered[0] ^= 1
        XCTAssertThrowsError(try RexAppcast.verify(tampered, release: release, publicKey: publicKey)) {
            XCTAssertEqual($0 as? RexInstallError, .badSignature)
        }
        XCTAssertThrowsError(try RexAppcast.verify(archive + Data([0]), release: release, publicKey: publicKey)) {
            XCTAssertEqual($0 as? RexInstallError, .lengthMismatch)
        }
        // Signed by someone else: Rex's pinned key rejects it.
        XCTAssertThrowsError(try RexAppcast.verify(archive, release: release)) {
            XCTAssertEqual($0 as? RexInstallError, .badSignature)
        }
    }
    #endif

    func testHarnessReadinessSeparatesEnrollmentFromAvailabilityAndAnUnknownSnapshot() {
        func account(_ readiness: AccountReadiness) -> AccountRecord {
            AccountRecord(id: "example", label: "Example", provider: .codex, readiness: readiness)
        }
        var spent = account(.ready)
        spent.usage = UsageSnapshot(observedAtSecs: 90,
                                    weekly: QuotaWindow(used: 10_000, resetsAtSecs: 110, windowSecs: 604_800))
        let blocked: [AccountRecord] = [
            spent, account(.signedOut), account(.held(reason: "paused")),
            account(.limited(resetsAtSecs: 115, reason: "quota")), account(.unknown("future")),
        ]
        XCTAssertEqual(HarnessSetupInventory(accounts: blocked, now: 100), .observed(enrolled: 5, ready: 0))
        XCTAssertEqual(HarnessSetupInventory(accounts: blocked, now: 110), .observed(enrolled: 5, ready: 1))
        XCTAssertEqual(HarnessSetupInventory(accounts: blocked + [account(.ready)], now: 100).title, "1 of 6 logins ready")
        XCTAssertEqual(HarnessSetupInventory(accounts: [], now: 100).title, "Add a login")
        XCTAssertEqual(HarnessSetupInventory.awaitingSnapshot.title, "Waiting for login status")
    }

    func testServiceCannotUseASavedLoginWithoutItsCommand() {
        let work = AccountRecord(id: "work", label: "Work", provider: .codex, readiness: .ready)
        let home = AccountRecord(id: "home", label: "Home", provider: .claude, readiness: .ready)
        let blocked = SetupChecklist(serviceReady: true, rexInstalled: true, accounts: [work], now: 100,
                                     unavailableClients: [.codex])
        XCTAssertFalse(blocked.isComplete)
        XCTAssertEqual(blocked.next, .harness)
        XCTAssertEqual(blocked.harnessDetail, "1 needs installation")
        let usable = SetupChecklist(serviceReady: true, rexInstalled: true, accounts: [work, home], now: 100,
                                    unavailableClients: [.codex])
        XCTAssertTrue(usable.isComplete)
        XCTAssertEqual(usable.harnesses, .observed(enrolled: 2, ready: 1))
        XCTAssertEqual(HarnessSetupInventory(accounts: [work, home], now: 100), .observed(enrolled: 2, ready: 2))
    }

    func testAntigravityProfileNeedsTheProvidersOwnImportReceipt() throws {
        let entry = AccountInventoryEntry(provider: .antigravity, accountId: "antigravity:local",
                                           source: "local", status: "existing", reason: nil)
        let unrelated = AccountInventoryEntry(provider: .codex, accountId: "codex:local",
                                               source: "local", status: "imported", reason: nil)
        let blocked = AccountInventoryEntry(provider: .antigravity, accountId: "antigravity:local",
                                             source: "local", status: "unavailable", reason: "busy")
        let other = AccountInventoryEntry(provider: .antigravity, accountId: "antigravity:other",
                                          source: "local", status: "existing", reason: nil)
        for inventory in [[], [blocked], [unrelated], [other]] {
            XCTAssertFalse(ImportAccountsResponse(imported: [], skipped: ["antigravity:local"], inventory: inventory)
                .includesAntigravityProfile)
        }
        XCTAssertTrue(ImportAccountsResponse(imported: [], skipped: [], inventory: [entry]).includesAntigravityProfile)
        XCTAssertFalse(ImportAccountsResponse(imported: [], skipped: []).includesAntigravityProfile)
    }

    func testSetupExplainsObservedBlockersAndWithdrawsThemOnRecovery() {
        func account(_ readiness: AccountReadiness) -> AccountRecord {
            AccountRecord(id: "fixture", label: "Private label", provider: .codex, readiness: readiness)
        }
        var spent = account(.ready)
        spent.usage = UsageSnapshot(observedAtSecs: 90,
                                    weekly: QuotaWindow(used: 10_000, resetsAtSecs: 110, windowSecs: 604_800))
        let rows = [account(.signedOut), account(.held(reason: "Private hold")), spent,
                    account(.limited(resetsAtSecs: nil, reason: "Private limit")), account(.unknown("Private code"))]
        let blocked = SetupChecklist(serviceReady: true, rexInstalled: true, accounts: rows, now: 100)
        XCTAssertEqual(blocked.harnessDetail, "1 signed out · 1 on hold · 1 at the usage limit · 1 limited · 1 with unconfirmed status")
        let reset = SetupChecklist(serviceReady: true, rexInstalled: true, accounts: rows, now: 110)
        XCTAssertEqual(reset.harnesses.title, "1 of 5 logins ready")
        var replaced = blocked
        replaced.harnesses = .awaitingSnapshot
        XCTAssertEqual(replaced.harnessDetail, HarnessSetupInventory.awaitingSnapshot.detail)
        replaced.harnessCount = 1
        XCTAssertEqual(replaced.harnessDetail, "These logins can start sessions.")
    }

    func testChecklistOffersTheNextStepAndGatesDispatchOnRex() {
        let fresh = SetupChecklist(serviceReady: true, rexInstalled: false, harnessCount: 0)
        XCTAssertEqual(fresh.next, .rex)
        XCTAssertEqual(fresh.doneCount, 1)
        XCTAssertFalse(fresh.canDispatch)

        let withRex = SetupChecklist(serviceReady: true, rexInstalled: true, harnessCount: 0)
        XCTAssertEqual(withRex.next, .harness)
        XCTAssertTrue(withRex.canDispatch)

        let done = SetupChecklist(serviceReady: true, rexInstalled: true, harnessCount: 2)
        XCTAssertTrue(done.isComplete)
        XCTAssertNil(done.next)
        XCTAssertEqual(SetupChecklist(serviceReady: false, rexInstalled: true, harnessCount: 1).next, .service)
    }
}

final class PermissionsTests: XCTestCase {
    func testWelcomeShowsOnANewInstallOnly() {
        XCTAssertTrue(OnboardingPolicy.showsAtLaunch(completed: false, existingDefaultsKeys: ["SUEnableAutomaticChecks", "NSWindow Frame x"]))
        XCTAssertFalse(OnboardingPolicy.showsAtLaunch(completed: false, existingDefaultsKeys: ["vapor.daemonURL"]))
        XCTAssertTrue(OnboardingPolicy.showsAtLaunch(completed: false, existingDefaultsKeys: [OnboardingPolicy.completedKey]))
        XCTAssertFalse(OnboardingPolicy.showsAtLaunch(completed: true, existingDefaultsKeys: []))
    }

    func testEachStatusOffersOneWayForward() {
        XCTAssertEqual(PermissionStatus.notDetermined.actionLabel, "Allow")
        XCTAssertEqual(PermissionStatus.denied.actionLabel, "Open Settings")
        XCTAssertTrue(PermissionStatus.needsApproval.opensSettings)
        XCTAssertNil(PermissionStatus.granted.actionLabel)
        XCTAssertNil(PermissionStatus.unavailable("Install Rex first.").actionLabel)
        for kind in PermissionKind.allCases {
            XCTAssertEqual(kind.settingsURL.scheme, "x-apple.systempreferences")
            XCTAssertFalse(kind.reason.isEmpty)
        }
        XCTAssertFalse(PermissionKind.microphone.isRecommended)
    }

    func testPagesRunInOrder() {
        XCTAssertEqual(OnboardingPage.logins.next, .routing)
        XCTAssertEqual(OnboardingPage.ready.next, nil)
        XCTAssertEqual(OnboardingPage.logins.previous, nil)
        XCTAssertEqual(OnboardingPage.allCases, [.logins, .routing, .permissions, .ready])
    }
}
