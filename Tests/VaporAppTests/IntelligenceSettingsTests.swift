// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
@testable import VaporUI
import XCTest
@testable import VaporApp

@MainActor
final class IntelligenceSettingsTests: XCTestCase {
    private func image(_ screen: String, _ width: CGFloat) -> URL {
        guard let dir = ProcessInfo.processInfo.environment["VAPOR_INTELLIGENCE_IMAGES"] else { return temporarySnapshotURL() }
        return URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent("\(screen)-\(Int(width)).png")
    }

    // spec[verify writing.send.draft-only]
    func testSettingsChangeTheComposerWithoutLaunchingOrMovingItsPicker() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let store = SnapshotRenderer.makeStore(nowSecs: 1_799_222_400, tasks: [], dispatchPrompt: "Check the sample")
        store.modelPreference = .init()
        store.selectedProvider = .claude
        let menus = VaporOverlayCoordinator()
        let composer = CGRect(x: 20, y: 35, width: 90, height: 28)
        menus.modelPickerAnchor = composer
        let view = ZStack {
            ComposerModelSetting(store: store, overlayCoordinator: menus).padding(8)
            VaporMenuOverlayHost(coordinator: menus)
        }
        .coordinateSpace(name: "vaporPanel")
        .environment(\.accessibilityEnabled, true)
        try SnapshotRenderer.renderPNG(view: view, to: temporarySnapshotURL(), size: CGSize(width: 284, height: 270)) { host in
            let button = try SnapshotRenderer.element(in: host, id: "vapor.settings.prompt-model", enabled: true)
            XCTAssertEqual(button.accessibilityPerformPress?(), true)
            XCTAssertNotNil(menus.modelPicker)
            XCTAssertTrue(menus.handleHardwareKey(.downArrow))
            XCTAssertTrue(menus.handleHardwareKey(.rightArrow))
            XCTAssertTrue(menus.handleHardwareKey(.downArrow))
            XCTAssertTrue(menus.handleHardwareKey(".", modifiers: .command))
            XCTAssertTrue(menus.handleHardwareKey(.return))
            XCTAssertEqual(store.modelPreference, .init(choice: .astra, ultra: true))
            XCTAssertNil(store.selectedProvider)
            XCTAssertEqual(store.dispatchPrompt, "Check the sample")
            XCTAssertTrue(store.state.tasks.isEmpty)
            XCTAssertNil(menus.modelPicker)
            XCTAssertEqual(menus.modelPickerAnchor, composer)
        }
    }

    // spec[verify ui.grid.assistive]
    func testPromptModelUsesTheCurrentScrollPositionInSettings() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let store = SnapshotRenderer.makeStore(nowSecs: 1_799_222_400, tasks: [])
        let menus = VaporOverlayCoordinator()
        let controller = VaporScrollController(wheelTargetsViewport: false)
        let view = ZStack(alignment: .topLeading) {
            VaporSmoothScrollView(controller: controller) {
                VStack(alignment: .leading, spacing: 0) {
                    Color.clear.frame(height: 110)
                    ComposerModelSetting(store: store, overlayCoordinator: menus)
                    Color.clear.frame(height: 450)
                }
            }
            .padding(.leading, 40).padding(.top, 22)
            VaporMenuOverlayHost(coordinator: menus)
        }
        .coordinateSpace(name: "vaporPanel")
        .environment(\.accessibilityEnabled, true)
        try SnapshotRenderer.renderPNG(view: view, to: temporarySnapshotURL(), size: CGSize(width: 540, height: 380)) { host in
            let button = try SnapshotRenderer.element(in: host, id: "vapor.settings.prompt-model", enabled: true)
            @MainActor func open() throws -> CGRect {
                XCTAssertEqual(button.accessibilityPerformPress?(), true)
                defer { menus.dismiss() }
                return try XCTUnwrap(menus.modelPicker?.sourceFrame)
            }
            let first = try open()
            let scroll = try XCTUnwrap(controller.scrollView)
            let clip = scroll.contentView
            clip.scroll(to: CGPoint(x: 0, y: 90))
            scroll.reflectScrolledClipView(clip)
            // An input event can arrive before the next SwiftUI layout.
            XCTAssertEqual(clip.bounds.minY, 90, accuracy: 1)
            let second = try open()
            XCTAssertGreaterThanOrEqual(first.minX, 39)
            XCTAssertEqual(second.minX, first.minX, accuracy: 1)
            XCTAssertEqual(second.minY, first.minY - 90, accuracy: 1)
        }
    }

    #if DEBUG
    // spec[verify summary.turn.automatic] spec[verify summary.reader.recovery]
    func testSessionExplainsTheFirstTurnCutoffWithoutChangingSettings() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let url = image("session-summary-cutoff", 320)
        try SnapshotRenderer.renderSessionSummaryCutoff(to: url)
        let capture = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: url)))
        XCTAssertEqual(capture.pixelsWide, 640)
        XCTAssertEqual(capture.pixelsHigh, 1040)
    }
    #endif

    // spec[verify summary.turn.automatic] spec[verify summary.reader.recovery]
    func testSessionShowsOneHostNoticeWhenTheFirstTurnCannotRun() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        for (used, issue, notice, absent) in [
            (0, "capacity", "The last check found too little available capacity. Vapor will check again.", "The last summary is waiting"),
            (19, "model", "Another turn needs more fuel.", "Waiting for fuel."),
            (0, "unavailable", "The last check on this Mac produced no verified summary. Original replies are still available.", "Waiting for fuel.")
        ] {
            let form = AutomaticSummaryForm(sessionProvider: .codex, sessionContext: .unknown,
                                            host: "studio", catalog: true, openPrompt: { XCTFail() }) { args in
                if args == ["history", "auto-summaries", "models"] {
                    return Data(#"{"host_id":"studio","availability":"ready","models":[{"model":"claude-sonnet-4-6","efforts":["low"]}]}"#.utf8)
                }
                XCTAssertEqual(args, ["history", "auto-summaries", "status"])
                return Data(#"""
                {"host_id":"studio","revision":3,"enabled":true,"source":"all","daily_microfuel":20000000,
                 "per_turn_microfuel":2000000,"used_microfuel":\#(used * 1_000_000),"reserved_microfuel":0,
                 "since":1799222427,"model":"sonnet","effort":"low","last_issue":"\#(issue)","last_generated_at_secs":0}
                """#.utf8)
            }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(VaporTheme.panelBg)
            .transaction { $0.disablesAnimations = true }
            .environment(\.accessibilityEnabled, true)
            for width: CGFloat in [320, 560] {
                try SnapshotRenderer.renderPNG(view: form, to: image("summary-" + issue, width),
                                               size: CGSize(width: width, height: 520)) { host in
                    _ = try SnapshotRenderer.element(in: host, text: "Refresh", enabled: true)
                    _ = try SnapshotRenderer.element(in: host, id: "vapor.summaries.session.cutoff")
                    if used > 0 {
                        _ = try SnapshotRenderer.element(in: host, id: "vapor.settings.summaries.fuel")
                    } else {
                        _ = try SnapshotRenderer.element(in: host, text: notice)
                    }
                    let spoken = SnapshotRenderer.chapterText(in: host).joined(separator: "\n")
                    XCTAssertEqual(spoken.components(separatedBy: notice).count, 2)
                    try SnapshotRenderer.rejectChapterText([absent, "Wait one second", "Checking available models", "Open new prompt"], in: host)
                }
            }
        }
    }

    // spec[verify summary.turn.automatic] spec[verify summary.reader.recovery]
    func testRefreshDistinguishesTheFirstSummaryFromModelAvailability() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let empty = "No summaries with these settings yet."
        let first = "Wait one second after saving. Start a new conversation and finish a turn."
        let issued: UInt64 = 1_799_222_427
        let start = Date(timeIntervalSince1970: Double(issued)).formatted(date: .abbreviated, time: .standard)
        let unavailable = Data(#"{"host_id":"studio","availability":"unavailable","models":[]}"#.utf8)
        let ready = Data(#"{"host_id":"studio","availability":"ready","models":[{"model":"claude-sonnet-4-6","efforts":["low"]}]}"#.utf8)
        for width: CGFloat in [284, 552] {
            var available = false
            var last: UInt64 = 0
            let form = AutomaticSummaryForm(host: "studio", catalog: true) { args in
                if args == ["history", "auto-summaries", "models"] { return available ? ready : unavailable }
                XCTAssertEqual(args, ["history", "auto-summaries", "status"])
                return Data(#"""
                {"host_id":"studio","revision":1,"enabled":true,"source":"all","daily_microfuel":20000000,
                 "per_turn_microfuel":2000000,"used_microfuel":\#(last == 0 ? 0 : 210000),"reserved_microfuel":0,
                 "since":\#(issued),"model":"sonnet","effort":"low","last_issue":"","last_generated_at_secs":\#(last)}
                """#.utf8)
            }
            .padding(8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(VaporTheme.panelBg)
            .transaction { $0.disablesAnimations = true }
            .environment(\.accessibilityEnabled, true)
            let size = CGSize(width: width, height: 510)
            try SnapshotRenderer.renderPNG(view: form, to: image("summary-waiting", width), size: size) { host in
                _ = try SnapshotRenderer.element(in: host, text: "Check models again", enabled: true)
                _ = try SnapshotRenderer.element(in: host, text: "The first turn must start after \(start).")
                _ = try SnapshotRenderer.element(in: host, text: empty)
                try SnapshotRenderer.rejectChapterText([first, "Last summary"], in: host)
                available = true
                let refresh = try SnapshotRenderer.element(in: host, text: "Refresh", enabled: true)
                XCTAssertEqual(refresh.accessibilityPerformPress?(), true)
                _ = try SnapshotRenderer.element(in: host, text: first)
                _ = try SnapshotRenderer.element(in: host, id: "vapor.summaries.edit", enabled: true)
                try SnapshotRenderer.rejectChapterText(["later replies won’t get summaries"], in: host)
            }
            try SnapshotRenderer.renderPNG(view: form, to: image("summary-first", width), size: size) { host in
                _ = try SnapshotRenderer.element(in: host, text: first)
                last = issued + 300
                let refresh = try SnapshotRenderer.element(in: host, text: "Refresh", enabled: true)
                XCTAssertEqual(refresh.accessibilityPerformPress?(), true)
                let stamp = Date(timeIntervalSince1970: Double(last)).formatted(date: .abbreviated, time: .standard)
                _ = try SnapshotRenderer.element(in: host, text: "Last summary on this Mac \(stamp)")
                try SnapshotRenderer.rejectChapterText([empty, first], in: host)
            }
        }
    }

    // spec[verify helper.vendor-setting]
    func testSetupCanContinueWithoutAWriteWhenOnlyStatusWorks() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let policy = Data(#"{"host_id":"studio","revision":0,"enabled":false,"source":"off","daily_microfuel":0,"per_turn_microfuel":0,"used_microfuel":0,"reserved_microfuel":0,"since":0,"model":"sonnet","effort":"low","last_issue":"","last_generated_at_secs":0}"#.utf8)
        var continued = 0
        let form = AutomaticSummaryForm(host: "studio", catalog: true, advance: { continued += 1 }) { arguments in
            if arguments.last == "status" { return policy }
            XCTAssertEqual(arguments, ["history", "auto-summaries", "models"])
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        .padding(8)
        .environment(\.accessibilityEnabled, true)
        try SnapshotRenderer.renderPNG(view: form, to: image("summary-recover", 284), size: CGSize(width: 284, height: 940)) { host in
            let skip = try SnapshotRenderer.element(in: host, id: "vapor.summaries.continue", enabled: true)
            XCTAssertEqual(continued, 0)
            XCTAssertEqual(skip.accessibilityPerformPress?(), true)
            XCTAssertEqual(continued, 1)
        }
    }

    func testDismissingTheInvitationIsLocalToTheReviewedHost() throws {
        let name = "vapor.summary-fixture." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let choice = SummaryInvitation.Dismissal(defaults: defaults)
        let studio = Array("studio".utf8)
        XCTAssertFalse(choice.matches(studio))
        choice.save(studio)
        XCTAssertTrue(SummaryInvitation.Dismissal(defaults: defaults).matches(studio))
        XCTAssertFalse(choice.matches(Array("studio-2".utf8)))
        choice.save([])
        XCTAssertTrue(choice.matches(studio))
    }

    private func routes(host: String = "studio", managed: Bool = false,
                        routine: [String] = ["opus", "neon", "sol"]) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "host": host, "managed": managed, "ready": ["claude","codex"],
            "allow_cross_provider": true, "allow_model_fallback": true,
            "example": ["from":"claude","to":"codex"],
            "preferences": ["version": 1, "taste": ["fable","opus"], "complex": ["astra","fable"], "routine": routine],
        ])
    }

    // spec[verify summary.turn.automatic] spec[verify routing.config.visible]
    // Packaged host fixture from the automatic Mission replay. A person
    // can turn summaries back on after using part of the day's allowance.
    func testReenableOnAHostWithOneLoginAndPriorUsage() async throws {
        let before = Data(#"""
        {"host_id":"studio","model":"sonnet","effort":"low","reserved_microfuel":0,
         "last_generated_at_secs":0,"last_issue":"","enabled":false,"source":"off","daily_microfuel":0,
         "per_turn_microfuel":0,"used_microfuel":2700000,"since":60,"revision":6}
        """#.utf8)
        let catalog = Data(#"""
        {"host_id":"studio","availability":"ready","models":[{"model":"claude-sonnet-4-6","efforts":["low","max"]}]}
        """#.utf8)
        let after = Data(#"""
        {"host_id":"studio","model":"claude-sonnet-4-6","effort":"max","reserved_microfuel":0,
         "last_generated_at_secs":0,"last_issue":"","enabled":true,"source":"all","daily_microfuel":6000000,
         "per_turn_microfuel":1000000,"used_microfuel":2700000,"since":61,"revision":7}
        """#.utf8)
        let review = Data(#"""
        {"allow_cross_provider":true,"allow_model_fallback":true,"example":{"from":"claude","to":null},
         "host":"studio","managed":false,"preferences":{"complex":["astra","fable","carbon","opus","neon","sol"],
         "routine":["opus","neon","sol"],"taste":["fable","opus","astra","carbon","sol","neon"],"version":1},
         "ready":["claude"]}
        """#.utf8)
        let routing = RoutingReview()
        await routing.load(host: "studio") { _, _ in review }
        let snapshot = try XCTUnwrap(routing.snapshot)
        XCTAssertEqual(snapshot.ready, [.claude])
        XCTAssertTrue(snapshot.limitExample.contains("waits for capacity"))

        let summaries = AutomaticSummaries(expectedHost: "studio", requiresCatalog: true)
        await summaries.read { _ in before }
        XCTAssertFalse(try XCTUnwrap(summaries.policy).undecided)
        await summaries.readModels { _ in catalog }
        summaries.selection = "claude-sonnet-4-6"
        XCTAssertEqual(summaries.choices, ["low", "max"])
        summaries.effort = "max"
        summaries.includeOthers = true
        summaries.daily = "6"
        summaries.perTurn = "1"
        let target = try XCTUnwrap(summaries.change(enabled: true))
        var calls: [[String]] = []
        let saved = await summaries.apply(target) { args in
            calls.append(args)
            return calls.count == 1 ? before : after
        }
        XCTAssertTrue(saved)
        XCTAssertEqual(calls.count, 3)
        XCTAssertEqual(calls.dropFirst().first, ["history", "auto-summaries", "on", "--source", "all",
            "--daily-fuel", "6", "--turn-fuel", "1", "--model", "claude-sonnet-4-6", "--effort", "max",
            "--if-host", "studio", "--if-revision", "6"])
        XCTAssertEqual(summaries.policy?.remaining, 3_300_000)
    }

    // spec[verify routing.config.visible] spec[verify routing.config.conditional-write+2]
    func testAReviewContainsNoPromptAndASaveConfirmsAllThreeOrders() async throws {
        let model = RoutingReview()
        let before = try routes()
        await model.load(host:"studio") { arguments, data in
            XCTAssertEqual(arguments, ["routing","review"])
            XCTAssertTrue(data.isEmpty)
            return before
        }
        let snapshot = try XCTUnwrap(model.snapshot)
        XCTAssertTrue(snapshot.limitExample.contains(ProviderKind.claude.displayName))
        XCTAssertTrue(snapshot.limitExample.contains("Codex"))
        model.begin()
        model.order = []
        model.order = ["sol","sol"]
        model.order = ["unlisted"]
        XCTAssertEqual(model.order,["opus","neon","sol"])
        XCTAssertFalse(model.canSave)
        model.order.swapAt(0,2)
        XCTAssertTrue(model.canSave)
        var writes = 0
        await model.save { arguments, data in
            if arguments == ["routing","review"] { return try self.routes(routine:["sol","neon","opus"]) }
            XCTAssertEqual(arguments,["routing","set","--if-unchanged-stdin"])
            writes += 1
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with:data) as? [String:Any])
            XCTAssertEqual(json["host"] as? String,"studio")
            let previous = try XCTUnwrap(json["expected"] as? [String:Any])
            let chosen = try XCTUnwrap(json["preferences"] as? [String:Any])
            XCTAssertEqual(previous["routine"] as? [String],["opus","neon","sol"])
            XCTAssertEqual(chosen["routine"] as? [String],["sol","neon","opus"])
            XCTAssertEqual(chosen["taste"] as? [String],previous["taste"] as? [String])
            XCTAssertEqual(chosen["complex"] as? [String],previous["complex"] as? [String])
            throw CocoaError(.fileWriteUnknown)
        }
        XCTAssertEqual(writes,1)
        XCTAssertEqual(model.snapshot?.preferences.routine,["sol","neon","opus"])
        XCTAssertNil(model.draft)
        XCTAssertFalse(model.busy)
    }

    func testRoutingDoesNotWriteUnknownForeignOrScopedSettings() async throws {
        let model = RoutingReview()
        for data in [try routes(host:"elsewhere"),try routes(routine:["auto"]),try routes(routine:["sol","sol"]),
                     try routes(managed:true),Data("{}".utf8)] {
            await model.load(host:"studio") { _,_ in data }
            model.begin()
            XCTAssertNil(model.draft)
            await model.save { _,_ in XCTFail("An unconfirmed host cannot save"); return data }
        }
        let before = try routes()
        await model.load(host:"studio") { _,_ in before }
        model.begin()
        model.order = ["terra"]
        await model.save { args,_ in
            if args == ["routing","review"] { return try self.routes(routine:["opus"]) }
            throw CocoaError(.fileWriteUnknown)
        }
        XCTAssertEqual(model.snapshot?.preferences.routine,["opus"])
        XCTAssertTrue(model.message?.contains("differs") == true)
    }

    // spec[verify summary.final.fallback] spec[verify helper.vendor-setting]
    func testSummaryDisclosureFitsCompactAndWideWithoutStartingACall() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let policy = Data(#"{"host_id":"studio","revision":0,"enabled":false,"source":"off","daily_microfuel":0,"per_turn_microfuel":0,"used_microfuel":0,"reserved_microfuel":0,"since":0,"model":"sonnet","effort":"low","last_issue":"","last_generated_at_secs":0}"#.utf8)
        let catalog = Data(#"{"host_id":"studio","availability":"ready","models":[{"model":"claude-sonnet-4-6","efforts":["low","medium"]}]}"#.utf8)
        for width: CGFloat in [284,552] {
            let form = AutomaticSummaryForm(host:"studio",catalog:true,advance:{ XCTFail("No automatic decision") }) { arguments in
                switch arguments.last {
                case "status": return policy
                case "models": return catalog
                default: XCTFail("A preview cannot send a turn"); return Data()
                }
            }
            .padding(8)
            .transaction { $0.disablesAnimations = true }
            .environment(\.accessibilityEnabled,true)
            try SnapshotRenderer.renderPNG(view:form,to: image("summary", width),size:CGSize(width:width,height:740)) { host in
                for id in ["send","decline","custom","sources","sample.reply"] {
                    _ = try SnapshotRenderer.element(in:host,id:"vapor.summaries." + id,enabled:true)
                }
            }
            try SnapshotRenderer.renderPNG(view: form, to: image("summary-options", width),
                                            size: CGSize(width: width, height: 900)) { host in
                for id in ["sample.reply", "custom", "choice.claude-sonnet-4-6", "choice.Medium"] {
                    let button = try SnapshotRenderer.element(in: host, id: "vapor.summaries." + id, enabled: true)
                    XCTAssertEqual(button.accessibilityPerformPress?(), true)
                }
                _ = try SnapshotRenderer.element(in: host, text: "Export my receipts")
                _ = try SnapshotRenderer.element(in: host, text: "Reserve 2 fuel per turn from 20 per UTC day. Medium reasoning effort.")
                _ = try SnapshotRenderer.element(in: host, id: "vapor.summaries.send", enabled: true)
                _ = try SnapshotRenderer.element(in: host, id: "vapor.summaries.decline", enabled: true)
            }
        }
    }

    func testRoutingReviewFitsCompactAndWideWithoutCallingAProvider() throws {
        _ = NSApplication.shared
        VaporFonts.register()
        let status = try routes()
        for width: CGFloat in [284,552] {
            let view = RoutingReviewForm(host: "studio", menus: VaporOverlayCoordinator()) { args,data in
                XCTAssertEqual(args,["routing","review"])
                XCTAssertTrue(data.isEmpty)
                return status
            }
            .padding(8)
            .transaction { $0.disablesAnimations = true }
            .environment(\.accessibilityEnabled,true)
            try SnapshotRenderer.renderPNG(view:view,to: image("routing", width),size:CGSize(width:width,height:640)) { host in
                _ = try SnapshotRenderer.element(in:host,id:"vapor.routing.example")
                _ = try SnapshotRenderer.element(in:host,id:"vapor.routing.edit",enabled:true)
            }
            try SnapshotRenderer.renderPNG(view: view, to: image("routing-order", width),
                                            size: CGSize(width: width, height: 880)) { host in
                let edit = try SnapshotRenderer.element(in: host, id: "vapor.routing.edit", enabled: true)
                XCTAssertEqual(edit.accessibilityPerformPress?(), true)
                let move = try SnapshotRenderer.element(in: host, id: "vapor.routing.move.opus.1", enabled: true)
                XCTAssertEqual(move.accessibilityPerformPress?(), true)
                _ = try SnapshotRenderer.element(in: host, text: "2. Opus")
                _ = try SnapshotRenderer.element(in: host, id: "vapor.routing.save", enabled: true)
            }
        }
    }
}
