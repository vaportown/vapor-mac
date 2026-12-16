// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import Foundation

/// A preview never needs the link's query, fragment, or a user-supplied
/// executable. Only a recognized forge route can produce a CLI request.
// spec[impl markdown.remote.no-fetch] spec[impl markdown.link.scheme-confirm]
package struct MarkdownLinkRequest: Hashable, Sendable {
    package enum Source: Hashable, Sendable {
        case github(String)
        case gitlab(String)
        case publicAPI(URL)
        case favicon(String)
    }

    package let source: Source
    let kind: MarkdownWebLink.Reference.Kind?
    package var limit: Int { kind == nil ? 128 * 1_024 : 512 * 1_024 }

    init?(_ link: MarkdownWebLink) {
        guard let reference = link.reference else {
            guard link.forge == nil, link.url.scheme?.lowercased() == "https", link.url.port == nil,
                  let host = link.url.host(percentEncoded: true)?.lowercased(), host != "vapor.town",
                  Self.acceptsIconHost(host) else { return nil }
            source = .favicon(host)
            kind = nil
            return
        }
        let repo = reference.repository
        let id = reference.id
        kind = reference.kind
        let resource: String
        switch reference.kind {
        case .repository: resource = ""
        case .issue: resource = "/issues/\(id)"
        case .pull: resource = reference.forge == .bitbucket ? "/pullrequests/\(id)" : "/pulls/\(id)"
        case .merge: resource = "/merge_requests/\(id)"
        case .commit: resource = switch reference.forge {
            case .gitlab: "/repository/commits/\(id)"
            case .bitbucket: "/commit/\(id)"
            case .gitea, .codeberg: "/git/commits/\(id)"
            case .github: "/commits/\(id)"
            }
        case .release: resource = reference.forge == .gitlab ? "/releases/\(id)" : "/releases/tags/\(id)"
        case .run: resource = "/actions/runs/\(id)" + (reference.attempt.map { "/attempts/\($0)" } ?? "")
        case .workflow: resource = "/actions/workflows/\(id)"
        case .pipeline: resource = "/pipelines/\(id)"
        case .job: resource = reference.forge == .gitlab ? "/jobs/\(id)" : "/actions/jobs/\(id)"
        case .discussion: return nil
        }
        switch reference.forge {
        case .github:
            source = .github("repos/\(repo)\(resource)")
        case .gitlab:
            source = .gitlab("projects/\(repo.replacingOccurrences(of: "/", with: "%2F"))\(resource)")
        case .codeberg, .gitea, .bitbucket:
            let base = reference.forge == .bitbucket
                ? "https://api.bitbucket.org/2.0/repositories" : "https://\(reference.forge.rawValue)/api/v1/repos"
            guard let url = URL(string: "\(base)/\(repo)\(resource)", encodingInvalidCharacters: false) else { return nil }
            source = .publicAPI(url)
        }
    }

    private static func acceptsIconHost(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard host.utf8.count <= 253, parts.count > 1, let last = parts.last,
              last.count >= 2, last.allSatisfy(\.isLetter),
              !["local", "localhost", "internal", "lan", "home", "invalid", "test", "example", "onion", "arpa"].contains(last)
        else { return false }
        return parts.allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
                && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
    }
}

/// Read only short display fields. Never render another document from an
/// API response, or use any of its URLs as the destination of a click.
struct MarkdownLinkSummary: Equatable, Sendable {
    let title: String
    let state: String?
    let detail: String

    init?(_ data: Data, kind: MarkdownWebLink.Reference.Kind) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func field(_ path: String) -> Any? {
            path.split(separator: ".").reduce(object as Any?) { value, key in (value as? [String: Any])?[String(key)] }
        }
        func text(_ keys: String...) -> String? {
            for key in keys {
                guard let raw = field(key) as? String else { continue }
                let line = raw.prefix(180).prefix(while: { !$0.isNewline })
                let visible = String(line.unicodeScalars.filter {
                    $0.properties.generalCategory != .control && $0.properties.generalCategory != .format
                }).trimmingCharacters(in: .whitespaces)
                if !visible.isEmpty { return visible }
            }
            return nil
        }
        let author = text("user.login", "author.username", "author.login", "author.display_name", "author_name",
                          "commit.author.name", "actor.login", "creator.username", "triggered_by.username")
        let branch = text("head.ref", "source_branch", "head_branch", "ref", "source.branch.name")
        var extras = [String?]()
        let heading: String?
        switch kind {
        case .workflow, .run, .job, .pipeline:
            heading = text("display_title", "name", "workflow_name", "ref", "sha")
            let number = field("run_number") as? Int
            let name = text("name", "workflow_name")
            extras = [name != heading ? name : nil, number.map { "#\($0)" }, branch != heading ? branch : nil, author]
        case .commit:
            heading = text("commit.message", "title", "message")
            extras = [author]
        case .release:
            heading = text("name", "tag_name")
            extras = [author]
        case .repository:
            heading = text("description", "full_name", "path_with_namespace", "name")
            extras = [text("language"), text("default_branch", "mainbranch.name")]
        case .issue, .pull, .merge, .discussion:
            heading = text("title")
            extras = [author, branch]
        }
        guard let heading else { return nil }
        title = heading
        if text("merged_at", "pull_request.merged_at") != nil || field("merged") as? Bool == true {
            state = "merged"
        } else if field("draft") as? Bool == true {
            state = "draft"
        } else {
            state = text("conclusion", "status", "state")?.lowercased().replacingOccurrences(of: "_", with: " ")
        }
        detail = extras.compactMap { $0 }.map { String($0.prefix(48)) }.joined(separator: " · ")
    }
}
#endif
