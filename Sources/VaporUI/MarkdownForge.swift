// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

/// A path alone doesn't identify a forge. Unknown routes and other hosts
/// keep their full address as the label and never reach an authenticated CLI.
// spec[impl markdown.link.target-shown] spec[impl markdown.remote.no-fetch]
enum MarkdownForge: String, Sendable {
    case github = "github.com"
    case gitlab = "gitlab.com"
    case bitbucket = "bitbucket.org"
    case codeberg = "codeberg.org"
    case gitea = "gitea.com"

    init?(_ url: URL) {
        guard url.scheme?.lowercased() == "https" else { return nil }
        let authority = url.absoluteString.dropFirst("https://".count).prefix { !"/?#".contains($0) }
        self.init(rawValue: authority.lowercased())
    }

    var name: String {
        switch self {
        case .github: "GitHub"
        case .gitlab: "GitLab"
        case .bitbucket: "Bitbucket"
        case .codeberg: "Codeberg"
        case .gitea: "Gitea"
        }
    }

    var glyph: String {
        switch self {
        case .github: "\u{F09B}"
        case .gitlab: "\u{F296}"
        case .bitbucket: "\u{F171}"
        case .codeberg, .gitea: "\u{EA68}"
        }
    }
}

extension MarkdownWebLink {
    struct Reference: Hashable, Sendable {
        enum Kind: String, Sendable {
            case repository, issue, commit, release, discussion, workflow, job, pipeline
            case pull = "pull request"
            case merge = "merge request"
            case run = "workflow run"
        }

        let forge: MarkdownForge
        let repository: String
        let kind: Kind
        let id: String
        let attempt: String?

        var label: String {
            switch kind {
            case .repository: repository
            case .pull, .issue, .discussion: "\(repository)#\(id)"
            case .merge: "\(repository)!\(id)"
            case .commit: "\(repository)@\(id.prefix(8))"
            case .release, .workflow: "\(repository) \(id)"
            case .run: "\(repository) run \(id)" + (attempt.map { " · attempt \($0)" } ?? "")
            case .pipeline, .job: "\(repository) \(kind.rawValue) \(id)"
            }
        }

        var open: String { "Open " + kind.rawValue }
        var copy: String {
            switch kind {
            case .commit: "Copy hash"
            case .release: "Copy tag"
            default: "Copy reference"
            }
        }
        var value: String { kind == .commit || kind == .release ? id : label }

        /// Parse only literal components. Never decode a slash or forward
        /// queries, fragments, or arbitrary extra components to the API.
        static func parse(_ url: URL, forge: MarkdownForge) -> Self? {
            var path = url.path(percentEncoded: true).dropFirst()
                .split(separator: "/", omittingEmptySubsequences: false)
            if path.last == "" { path.removeLast() }
            let separator = forge == .gitlab ? path.firstIndex(of: "-") : nil
            guard path.count >= 2, path.indices.allSatisfy({ i in
                let part = path[i]
                if i == separator { return true }
                return !part.isEmpty && part != "." && part != ".." && part.utf8.count <= 100
                    && part.first != "-" && part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-._+".contains($0)) }
            }) else { return nil }
            let project = path.prefix(separator ?? 2)
            guard project.count >= 2 else { return nil }
            if forge == .github, ["features", "orgs", "settings", "users", "marketplace", "topics", "apps",
                                  "login", "account", "sponsors", "collections", "explore"].contains(path[0].lowercased()) {
                return nil
            }
            let repository = project.joined(separator: "/")
            let route = Array(path.dropFirst(separator.map { $0 + 1 } ?? 2))
            func reference(_ kind: Kind, _ id: Substring, attempt: Substring? = nil) -> Self {
                Self(forge: forge, repository: repository, kind: kind, id: String(id), attempt: attempt.map(String.init))
            }
            func number(_ value: Substring) -> Bool {
                value.first != "0" && value.allSatisfy(\.isNumber) && UInt64(value) != nil
            }
            if route.isEmpty, separator == nil {
                return reference(.repository, "")
            }
            guard route.count >= 2, forge != .gitlab || separator != nil else { return nil }
            if forge == .github, route[0] == "actions", route.count >= 3 {
                let id = route[2]
                if route[1] == "workflows", route.count == 3,
                   number(id) || id.hasSuffix(".yml") || id.hasSuffix(".yaml") { return reference(.workflow, id) }
                guard route[1] == "runs", number(id) else { return nil }
                if route.count == 3 { return reference(.run, id) }
                if route.count == 5, number(route[4]) {
                    if route[3] == "job" { return reference(.job, route[4]) }
                    if route[3] == "attempts" { return reference(.run, id, attempt: route[4]) }
                }
            }
            if route.count == 3, route.starts(with: ["releases", "tag"]),
               forge == .github || forge == .codeberg || forge == .gitea {
                return reference(.release, route[2])
            }
            let id = route[1]
            if number(id), route.count == 3 {
                switch (forge, route[0]) {
                case (.github, "pull") where ["files", "checks", "commits", "changes"].contains(route[2]):
                    return reference(.pull, id)
                case (.gitlab, "merge_requests") where ["diffs", "commits", "pipelines"].contains(route[2]):
                    return reference(.merge, id)
                case (.bitbucket, "pull-requests") where ["overview", "diff", "commits"].contains(route[2]):
                    return reference(.pull, id)
                default: return nil
                }
            }
            guard route.count == 2 else { return nil }
            if route[0] == (forge == .bitbucket ? "commits" : "commit"),
               (7...40).contains(id.count), id.allSatisfy(\.isHexDigit) { return reference(.commit, id) }
            if forge == .gitlab, route[0] == "releases" { return reference(.release, id) }
            guard number(id) else { return nil }
            switch (forge, route[0]) {
            case (_, "issues"): return reference(.issue, id)
            case (.github, "discussions"): return reference(.discussion, id)
            case (.gitlab, "merge_requests"): return reference(.merge, id)
            case (.gitlab, "pipelines"): return reference(.pipeline, id)
            case (.gitlab, "jobs"): return reference(.job, id)
            case (.github, "pull"), (.bitbucket, "pull-requests"), (.codeberg, "pulls"), (.gitea, "pulls"):
                return reference(.pull, id)
            default: return nil
            }
        }
    }
}
