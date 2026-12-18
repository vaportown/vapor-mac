// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import SwiftUI
import VaporMacCore
import VaporUI

/// The `landing-pull-requests` journey's checkpoints: sessions whose pull request `vapord`
/// is landing, one per phase, in Home's session list at the panel's width and a narrower
/// one, and in the main window's grid at its default and minimum sizes. The sessions are synthetic.
extension SnapshotRenderer {
    static func renderLanding(to dirURL: URL, baseNow: UInt64) throws -> [String] {
        func store() -> PoolStore {
            makeStore(nowSecs: baseNow, tasks: landingTasks(nowSecs: baseNow))
        }
        // The panel scrolls, so the list is drawn on its own at a height that fits every row.
        func list(_ size: CGSize) -> AnyView {
            let source = store()
            return AnyView(
                MenuSessionsView(store: source, overlayCoordinator: VaporOverlayCoordinator(),
                          rows: MenuSessionsView.sections(in: source).active)
                    .padding(.vertical, 8)
                    .frame(width: size.width, height: size.height, alignment: .top)
                    .background(VaporTheme.panelBg)
                    .preferredColorScheme(.dark)
            )
        }
        let panel = CGSize(width: VaporTheme.panelWidth, height: 800)
        let narrow = CGSize(width: 280, height: 800)
        let specs: [WindowSpec] = [
            ("94-home-landing.png", panel, { list(panel) }),
            ("95-home-landing-narrow.png", narrow, { list(narrow) }),
            ("96-main-landing.png", CGSize(width: 1280, height: 800), { makeMainWindow(store: store()) }),
            ("97-main-landing-narrow.png", MainWindowMetrics.minimumSize, {
                makeMainWindow(store: store()) { model, _ in model.compactLayout = true }
            }),
        ]
        return try specs.map { spec in
            let url = dirURL.appendingPathComponent(spec.filename)
            try renderPNG(view: spec.makeView(), to: url, size: spec.size)
            return url.path
        }
    }

    /// One session per landing phase, each at an empty prompt, beside a session that is
    /// working, one that is ready, and one that needs the person.
    static func landingTasks(nowSecs: UInt64) -> [TaskRecord] {
        func facet(_ phase: String, pr: Int64 = 84, repo: String = "vaportown/vapor",
                   passed: Int64, total: Int64, detail: String = "", merge: Bool = true) -> JSONValue {
            var object: [String: JSONValue] = [
                "repo": .string(repo), "pr": .int(pr),
                "url": .string("https://github.com/\(repo)/pull/\(pr)"),
                "phase": .string(phase),
                "checks_passed": .int(passed), "checks_total": .int(total),
            ]
            if !detail.isEmpty { object["detail"] = .string(detail) }
            // vapord leaves the field out for a landing it merges.
            if !merge { object["merge"] = .bool(false) }
            return .object(object)
        }
        var age: UInt64 = 0
        func session(_ title: String, project: String = "vapor", state: TaskState = .idle,
                     headline: String = "Ready", attention: TaskAttention? = nil,
                     landing: JSONValue? = nil) -> TaskRecord {
            age += 41
            return TaskRecord(
                id: "landing-\(title)",
                prompt: "",
                title: title,
                provider: age % 82 == 0 ? .codex : .claude,
                cwd: "/home/dev/src/\(project)",
                project: project,
                rexSession: project,
                rexBlock: "blk-\(age)",
                accountId: age % 82 == 0 ? "codex:team" : "claude:work",
                state: state,
                headline: headline,
                createdAtSecs: nowSecs - 3_600 - age,
                updatedAtSecs: nowSecs - age,
                tier: .frontier,
                model: age % 82 == 0 ? "gpt-5.2-codex" : "claude-opus-4-6",
                attention: attention,
                facets: landing.map { [TaskLanding.facetKey: $0] } ?? [:]
            )
        }
        return [
            session("review-auth-flow", state: .waiting, headline: "Allow Bash: cargo test --workspace",
                    attention: TaskAttention(kind: .permission, message: "Allow Bash: cargo test --workspace",
                                             sinceSecs: nowSecs - 95)),
            session("rate-limit-backoff", state: .working, headline: "Running cargo test --workspace"),
            session("checks-not-started", landing: facet("checking", pr: 84, passed: 0, total: 5)),
            session("checks-running", landing: facet("checking", pr: 85, passed: 3, total: 5)),
            session("check-failed", landing: facet("failed", pr: 86, passed: 4, total: 5, detail: "Required failed")),
            session("merge-queued", landing: facet("merging", pr: 87, passed: 5, total: 5)),
            session("watch-only-running", landing: facet("checking", pr: 94, passed: 3, total: 5, merge: false)),
            session("watch-only-passed", landing: facet("checking", pr: 88, passed: 5, total: 5, detail: "checks passed",
                                                        merge: false)),
            session("watch-only-failed", landing: facet("failed", pr: 95, passed: 4, total: 5, detail: "Required failed",
                                                        merge: false)),
            session("merge-refused", landing: facet("checking", pr: 89, passed: 5, total: 5,
                                                    detail: "the merge could not be queued")),
            session("relay-worker-durable-object-migration", project: "vapor-cloud-relay-worker",
                    landing: facet("failed", pr: 104_857, repo: "vaportown-infrastructure/vapor-cloud-relay-worker",
                                   passed: 31, total: 48,
                                   detail: "integration-tests-ubuntu-24.04-arm64-postgres-17 and 3 more failed")),
            session("docs-cli-flags"),
            session("merged", landing: facet("merged", pr: 90, passed: 5, total: 5)),
            session("merged-advisory-running", landing: facet("advisory", pr: 91, passed: 5, total: 7)),
            session("merged-advisory-failed", landing: facet("merged", pr: 92, passed: 6, total: 7,
                                                             detail: "CodeQL failed after the merge")),
            session("landing-cancelled", headline: "Opened pull request #93",
                    landing: facet("abandoned", pr: 93, passed: 2, total: 5, detail: "cancelled")),
        ]
    }
}
