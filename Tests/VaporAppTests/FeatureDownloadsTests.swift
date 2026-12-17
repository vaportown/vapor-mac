// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation
import VaporML
import XCTest
@testable import VaporApp

@MainActor
final class FeatureDownloadsTests: XCTestCase {
    typealias Item = FeatureDownloads.Item
    typealias Feature = FeatureDownloads.Feature

    private let quiet = Item(id: .quietSpeech, bytes: 1_066_972, phase: .available)
    private let names = Item(id: .names, bytes: 102_850_009, phase: .available)
    private let fallback = Item(id: .dictation, bytes: 632_165_199, phase: .available)
    private let meaning = Item(id: .meaning, bytes: 1_130_721_704, phase: .available)

    // spec[verify settings.local-models.hidden]
    func testWelcomeHasNoEffectsUntilStartedAndExamplesNeverReadTheMac() {
        let downloads = FeatureDownloads(read: { XCTFail("Unexpected disk access"); return [] },
                                          fetch: { _, _, _ in XCTFail("Unexpected download") })
        downloads.refresh()
        XCTAssertNil(downloads.inspection)
        for state in [FeatureDownloads.Example.available, .downloading, .interrupted, .installed, .damaged] {
            downloads.showExample(state)
            downloads.refresh()
            downloads.download(.meaning)
            XCTAssertNil(downloads.inspection)
            XCTAssertTrue(downloads.jobs.isEmpty)
            XCTAssertEqual(downloads.items.map(\.id), [.quietSpeech, .meaning])
        }
    }

    func testBundledSpeechSkipsTheFallbackAndOnlyParakeetUsesNames() {
        var files = [fallback, quiet, names, meaning]
        XCTAssertEqual(FeatureDownloads.relevant(files, speechAvailable: true), [quiet, meaning])
        XCTAssertEqual(FeatureDownloads.relevant(files, speechAvailable: false), [fallback, meaning])
        files[0].phase = .installed
        XCTAssertEqual(FeatureDownloads.relevant(files, speechAvailable: true), [quiet, names, meaning])
    }

    func testDamagedHelpersRequireAChoiceAndIncompleteSpeechDoesNotDownloadNames() async {
        var speech = fallback
        speech.needsRepair = true
        var helper = quiet
        helper.needsRepair = true
        let files = FeatureDownloads.relevant([speech, helper, names, meaning], speechAvailable: true)
        XCTAssertEqual(files, [speech, helper, meaning])
        var attempts = 0
        let downloads = FeatureDownloads(read: { files }, fetch: { item, automatic, _ in
            XCTAssertFalse(automatic)
            XCTAssertTrue(item.needsRepair)
            attempts += 1
        })
        downloads.start(automatic: true)
        await downloads.inspection?.value
        XCTAssertTrue(downloads.jobs.isEmpty)
        XCTAssertEqual(attempts, 0)
        downloads.download(.quietSpeech)
        await downloads.jobs[.quietSpeech]?.value
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(downloads.items.first { $0.id == .quietSpeech }?.phase, .installed)
        XCTAssertEqual(downloads.items.first { $0.id == .quietSpeech }?.needsRepair, false)
    }

    func testOnlyRelevantSmallSpeechFilesStartAutomaticallyWithinTheCombinedLimit() async {
        for (files, expected) in [
            ([quiet, meaning], [Feature.quietSpeech]),
            ([fallback, meaning], []),
            ([quiet, names, meaning], [.quietSpeech, .names]),
            ([quiet, Item(id: .names, bytes: LocalModelDownload.automaticByteLimit, phase: .available)], [.quietSpeech]),
            ([Item(id: .quietSpeech, bytes: 0, phase: .available),
              Item(id: .names, bytes: LocalModelDownload.automaticByteLimit + 1, phase: .available),
              Item(id: .meaning, bytes: 10, phase: .available)], []),
            ([Item(id: .quietSpeech, bytes: 100, phase: .installed)], [])
        ] {
            var calls: [Feature] = []
            let downloads = FeatureDownloads(read: { files }, fetch: { item, automatic, _ in
                XCTAssertTrue(automatic)
                calls.append(item.id)
            })
            downloads.start(automatic: true)
            downloads.start(automatic: true)
            await downloads.inspection?.value
            for job in Array(downloads.jobs.values) { await job.value }
            XCTAssertEqual(Set(calls), Set(expected))
            XCTAssertEqual(calls.count, expected.count)
        }
    }

    func testRetryAfterAnInterruptedDownloadKeepsOneJobAndDetectsExternalInstalls() async {
        var calls = 0
        var reads = 0
        let downloads = FeatureDownloads(read: {
            reads += 1
            if reads == 1 { throw CocoaError(.fileReadCorruptFile) }
            var item = self.quiet
            if reads > 2 { item.phase = .installed }
            return [item, self.meaning]
        }, fetch: { item, automatic, _ in
            XCTAssertFalse(automatic)
            XCTAssertEqual(item.id, .meaning)
            calls += 1
            if calls == 1 { throw URLError(.networkConnectionLost) }
        })
        downloads.start(automatic: false)
        await downloads.inspection?.value
        XCTAssertTrue(downloads.readFailed)
        downloads.refresh()
        await downloads.inspection?.value
        XCTAssertFalse(downloads.readFailed)
        XCTAssertTrue(downloads.jobs.isEmpty)
        for _ in 0..<10 { downloads.download(.meaning) }
        await downloads.jobs[.meaning]?.value
        XCTAssertEqual(calls, 1)
        guard case .failed = downloads.items.last?.phase else { return XCTFail("Expected retry") }
        downloads.refresh()
        await downloads.inspection?.value
        XCTAssertEqual(downloads.items.first?.phase, .installed)
        guard case .failed = downloads.items.last?.phase else { return XCTFail("Lost retry") }
        downloads.download(.meaning)
        await downloads.jobs[.meaning]?.value
        XCTAssertEqual(downloads.items.last?.phase, .installed)
        downloads.download(.meaning)
        XCTAssertTrue(downloads.jobs.isEmpty)
        XCTAssertEqual(calls, 2)
    }

    func testConcurrentSearchAndDictationRefreshTheSpeechOptionsOnceBothFinish() async {
        var installed = Set<Feature>()
        let downloads = FeatureDownloads(read: {
            let files = [self.fallback, self.quiet, self.names, self.meaning].map { item in
                Item(id: item.id, bytes: item.bytes, phase: installed.contains(item.id) ? .installed : .available)
            }
            return FeatureDownloads.relevant(files, speechAvailable: false)
        }, fetch: { item, _, _ in installed.insert(item.id) })
        downloads.start(automatic: false)
        await downloads.inspection?.value
        downloads.download(.dictation)
        downloads.download(.meaning)
        for job in Array(downloads.jobs.values) { await job.value }
        await downloads.inspection?.value
        XCTAssertEqual(installed, [.dictation, .meaning])
        XCTAssertEqual(downloads.items.map(\.id), [.quietSpeech, .names, .meaning])
        XCTAssertEqual(downloads.items.last?.phase, .installed)
    }

    func testCancellationSurvivesRelaunchAndOldProgressCannotReplaceANewDownload() async throws {
        let suite = "FeatureDownloadsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var prior: (@Sendable (Int64) -> Void)?
        let downloads = FeatureDownloads(read: { [self.quiet] }, fetch: { item, automatic, report in
            if automatic {
                prior = report
                report(item.bytes / 2)
                report(0)
            } else {
                prior?(item.bytes)
                report(item.bytes / 4)
            }
            try await Task.sleep(for: .seconds(3))
        }, preferences: defaults)
        downloads.start(automatic: true)
        await downloads.inspection?.value
        for expected in [50, 25] {
            if expected == 25 { downloads.download(.quietSpeech) }
            let job = try XCTUnwrap(downloads.jobs[.quietSpeech])
            let deadline = ContinuousClock.now.advanced(by: .seconds(1))
            while case .downloading(_, 0) = downloads.items.first?.phase, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            guard case .downloading(_, let progress) = downloads.items.first?.phase else { return XCTFail("Lost download") }
            XCTAssertEqual(progress, expected)
            downloads.cancel(.quietSpeech)
            await job.value
            XCTAssertEqual(downloads.items.first?.phase, .cancelled)
        }
        let restarted = FeatureDownloads(read: { [self.quiet] }, fetch: { _, automatic, _ in
            XCTAssertFalse(automatic)
        }, preferences: defaults)
        restarted.start(automatic: true)
        await restarted.inspection?.value
        XCTAssertTrue(restarted.jobs.isEmpty)
        restarted.download(.quietSpeech)
        await restarted.jobs[.quietSpeech]?.value
        XCTAssertEqual(restarted.items.first?.phase, .installed)
        XCTAssertNil(defaults.object(forKey: Feature.quietSpeech.pauseKey))
    }

    func testMeteredNetworkOffersManualDownloadAndErrorsOmitFilePaths() {
        let metered = URLError(.notConnectedToInternet, userInfo: [NSURLErrorNetworkUnavailableReasonKey: 1])
        XCTAssertEqual(FeatureDownloads.failure(metered, automatic: true), .deferred)
        XCTAssertNotEqual(FeatureDownloads.failure(metered, automatic: false), .deferred)
        let file = "private/example/path"
        let error = ModelStoreError.unavailable(file)
        guard case .failed(let message) = FeatureDownloads.failure(error, automatic: false) else {
            return XCTFail("Verification failure was hidden")
        }
        XCTAssertFalse(message.contains(file))
    }
}
