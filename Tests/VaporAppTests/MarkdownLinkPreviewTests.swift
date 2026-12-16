// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import AppKit
import XCTest
@testable import VaporApp
@testable import VaporUI

final class MarkdownLinkPreviewTests: XCTestCase {
    private func request(_ path: String) throws -> MarkdownLinkRequest {
        try XCTUnwrap(MarkdownWebLink("https://" + path).flatMap(MarkdownLinkRequest.init), path)
    }

    // spec[verify markdown.link.scheme-confirm] spec[verify markdown.remote.no-fetch]
    func testOnlyFixedAPIPathsReachTheSignedInClients() throws {
        for (path, cli, host, endpoint) in [
            ("github.com/team/repo", "gh", "github.com", "repos/team/repo"),
            ("github.com/team/repo/pull/26/files?tab=checks#discussion", "gh", "github.com", "repos/team/repo/pulls/26"),
            ("github.com/team/repo/actions/runs/49701884592", "gh", "github.com", "repos/team/repo/actions/runs/49701884592"),
            ("github.com/team/repo/actions/workflows/ci.yml", "gh", "github.com", "repos/team/repo/actions/workflows/ci.yml"),
            ("github.com/team/repo/actions/runs/12/attempts/2", "gh", "github.com", "repos/team/repo/actions/runs/12/attempts/2"),
            ("github.com/team/repo/actions/runs/12/job/35#step:1:4", "gh", "github.com", "repos/team/repo/actions/jobs/35"),
            ("gitlab.com/group/web/demo/-/merge_requests/42", "glab", "gitlab.com", "projects/group%2Fweb%2Fdemo/merge_requests/42"),
            ("gitlab.com/group/demo/-/merge_requests/4/diffs", "glab", "gitlab.com", "projects/group%2Fdemo/merge_requests/4"),
            ("gitlab.com/group/demo/-/pipelines/8", "glab", "gitlab.com", "projects/group%2Fdemo/pipelines/8"),
            ("gitlab.com/group/demo/-/commit/abc12345", "glab", "gitlab.com", "projects/group%2Fdemo/repository/commits/abc12345"),
        ] {
            let resource = try request(path)
            let command = try XCTUnwrap(MarkdownPreviewLoader.command(resource, executable: { _ in true }))
            XCTAssertEqual(command.path, "/opt/homebrew/bin/" + cli)
            XCTAssertEqual(command.arguments, ["api", "--hostname", host, "--method", "GET", endpoint])
            let publicRequest = try XCTUnwrap(MarkdownPreviewLoader.command(resource, executable: { _ in false }))
            XCTAssertEqual(publicRequest.path, "/usr/bin/curl")
            XCTAssertTrue(publicRequest.arguments.last?.hasSuffix("/" + endpoint) == true)
        }

        for path in ["github.com/a/b/pull/0", "github.com/a/b/issues/2/../4", "github.com/a/b/releases/tag/..",
                     "github.com/a/b/pull/99999999999999999999999999", "gitlab.com/a/%2Fb/-/jobs/4",
                     "github.com/features/actions", "github.com/settings/profile", "github.com/a/b/actions/workflows/-v",
                     "github.com/a/b/blob/main/a.swift#L10", "gitlab.com/a/b/-/jobs/-1", "github.com/a/b/releases/tag/%2fhi"] {
            let link = try XCTUnwrap(MarkdownWebLink("https://" + path), path)
            XCTAssertEqual(link.label, path)
            XCTAssertNil(MarkdownLinkRequest(link), path)
        }
        for (source, target) in [
            ("bitbucket.org/team/repo/pull-requests/6", "https://api.bitbucket.org/2.0/repositories/team/repo/pullrequests/6"),
            ("codeberg.org/team/repo/pulls/17", "https://codeberg.org/api/v1/repos/team/repo/pulls/17"),
            ("gitea.com/team/repo/issues/5", "https://gitea.com/api/v1/repos/team/repo/issues/5"),
        ] {
            XCTAssertEqual(try request(source).source, .publicAPI(try XCTUnwrap(URL(string: target))))
        }
    }

    // spec[verify markdown.link.target-shown] spec[verify markdown.remote.no-fetch]
    func testOrdinaryLinksKeepTheFullPathButOnlyRequestAnOriginIcon() throws {
        let address = "github.com.example.org/team//web/pull/19?q=a%20b#comment"
        let link = try XCTUnwrap(MarkdownWebLink("https://" + address))
        XCTAssertEqual(link.label, address)
        let resource = try request(address)
        XCTAssertEqual(resource.source, .favicon("github.com.example.org"))
        let command = try XCTUnwrap(MarkdownPreviewLoader.command(resource, resolve: { _ in "192.0.2.4" }))
        XCTAssertEqual(command.path, "/usr/bin/curl")
        XCTAssertEqual(command.arguments.last, "https://github.com.example.org/favicon.ico")
        XCTAssertFalse(command.arguments.contains("--location"))
        XCTAssertTrue(command.arguments.contains("github.com.example.org:443:192.0.2.4"))
        XCTAssertNil(MarkdownPreviewLoader.command(resource, resolve: { _ in nil }))

        for path in ["localhost", "intranet", "internal.local", "127.0.0.1", "[::1]", "foo.invalid", "192.168.32.3",
                     "github.com:443/team/repo/pull/4", "vapor.town/news/story"] {
            XCTAssertNil(MarkdownWebLink("https://" + path).flatMap(MarkdownLinkRequest.init), path)
        }
        for (a, b) in [(0, 0), (127, 0), (10, 1), (100, 64), (169, 254), (172, 31), (192, 168), (224, 0)] {
            XCTAssertFalse(MarkdownPreviewLoader.isPublic(UInt32(a), UInt32(b), 0))
        }
    }

    // spec[verify markdown.text.invisible-shown]
    func testPreviewUsesTheResultAndTreatsRemoteTitlesAsText() throws {
        let pull = Data(#"{"title":"Edit \u202emenu\nother","state":"closed","merged_at":"2026-01-01","user":{"login":"sam"},"head":{"ref":"fix/menu"},"url":"https://example.invalid"}"#.utf8)
        let run = Data(#"{"name":"Production deploy","run_number":441,"head_branch":"main","conclusion":"success","status":"completed"}"#.utf8)
        let mr = Data(#"{"title":"[build](ignore)","state":"opened","author":{"username":"alex"},"source_branch":"jobs"}"#.utf8)
        let commit = Data(#"{"commit":{"message":"First line\nbody","author":{"name":"Blake"}}}"#.utf8)
        let merged = try XCTUnwrap(MarkdownLinkSummary(pull, kind: .pull))
        XCTAssertEqual(merged.title, "Edit menu")
        XCTAssertEqual(merged.state, "merged")
        XCTAssertEqual(merged.detail, "sam · fix/menu")
        let deployed = try XCTUnwrap(MarkdownLinkSummary(run, kind: .run))
        XCTAssertEqual(deployed.title, "Production deploy")
        XCTAssertEqual(deployed.state, "success")
        XCTAssertEqual(deployed.detail, "#441 · main")
        XCTAssertEqual(MarkdownLinkSummary(mr, kind: .merge)?.detail, "alex · jobs")
        XCTAssertEqual(MarkdownLinkSummary(mr, kind: .merge)?.title, "[build](ignore)")
        XCTAssertEqual(MarkdownLinkSummary(commit, kind: .commit)?.title, "First line")
        for bad in ["{}", "[]", "not JSON", #"{"title":[]}"#, #"{"message":"Login required"}"#] {
            XCTAssertNil(MarkdownLinkSummary(Data(bad.utf8), kind: .pull))
        }
    }

    private actor Fixture {
        var calls = 0
        func read(_ request: MarkdownLinkRequest) -> Data? {
            calls += 1
            switch request.source {
            case .favicon("site.example.org"): return Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")
            case .favicon("bad.example.org"): return Data("<svg></svg>".utf8)
            case .favicon("oversized.example.org"): return Data(count: request.limit + 1)
            default: return nil
            }
        }
    }

    // spec[verify markdown.remote.no-fetch]
    @MainActor func testShareTheIconByOriginAndBoundUntrustedDataAndFailures() async throws {
        let fixture = Fixture()
        let previews = MarkdownLinkPreviews { await fixture.read($0) }
        let first = try request("site.example.org/a")
        let second = try request("site.example.org/b?test=2")
        XCTAssertEqual(first, second)
        XCTAssertNil(previews.cached(first))
        let initial = await fixture.calls
        XCTAssertEqual(initial, 0)
        async let a = previews.preview(first)
        async let b = previews.preview(second)
        guard case .icon(let icon) = await a, case .icon = await b else { return XCTFail("Expected a local icon") }
        XCTAssertEqual(icon.width, 1)
        for bad in ["bad.example.org", "oversized.example.org", "offline.example.org"] {
            let request = try request(bad)
            guard case .unavailable = await previews.preview(request),
                  case .unavailable = await previews.preview(request) else { return XCTFail(bad) }
        }
        let final = await fixture.calls
        XCTAssertEqual(final, 4)
    }
}
