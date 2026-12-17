// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
#if DEBUG
import AppKit
import CryptoKit
import SwiftUI
import VaporMacCore
import VaporUI

extension SnapshotRenderer {
    // spec[verify library.reader.markdown] spec[verify library.reader.open] spec[verify app.music.project]
    static func renderLibrary(in folder: URL) throws -> [String] {
        let subject = FieldSubject(kind: .mission, id: "research", host: "demo", project: "paper")
        let article = String(repeating: "d", count: 32)
        let projectID = "f_" + String(repeating: "1", count: 26)
        let audioID = "f_" + String(repeating: "2", count: 26)
        let score = "v19.Night-Bus/tempo=165/keys:ep/A=chords:Am;keys:1-3-5-3-"
        let project = Data(#"{"version":1,"score":"\#(score)","credits":[]}"#.utf8)
        let hash = SHA256.hash(data: project).map { String(format: "%02x", $0) }.joined()
        let tabs = Data("""
        {"host_id":"demo","kind":"mission","id":"research","revision":2,"tabs":[
          {"app":"links","title":"Reading list","id":"articles"},
          {"app":"music","title":"Draft","id":"take-\(hash)","target":"\(projectID):\(audioID)"}]}
        """.utf8)
        let choices = try ConversationPanel.read(tabs, for: subject).tabs
        guard let tab = choices.last else { throw CocoaError(.fileReadCorruptFile) }
        @MainActor final class Activity {
            var attempts = 0
            var copied = [String]()
        }
        let activity = Activity()
        let library = PanelLibrary(links: true) { scope, action, file, _ in
            guard scope == subject else { throw CancellationError() }
            switch action {
            case .status: return Data(#"{"enabled":false}"#.utf8)
            case .read, .list:
                let text = action == .read ? "## Day one\\n\\nUse the old trail.\\f## Day two\\n\\nFollow the creek." : ""
                let row = """
                {"id":"\(article)","revision":1,"url":"https://example.org/route.pdf","title":"Trail notes",
                "summary":"Excerpt · Two walks by the river.","format":"pdf","markdown":"\(text)","kept":false}
                """
                if action == .read { return Data(row.utf8) }
                return Data("""
                {"mode":"lexical","hits":[{"item":\(row),"page":2,"headings":["Day two"],"excerpt":"Follow the creek."}]}
                """.utf8)
            case .meta where file == projectID:
                return Data("""
                {"id":"\(projectID)","bytes":\(project.count),"sha256":"\(hash)","name":"Night.vmusic",
                 "mime":"application/vnd.vapor.music+json"}
                """.utf8)
            case .cat where file == projectID: return project
            default:
                activity.attempts += 1
                throw CancellationError()
            }
        }

        let paths = ["links-library", "links-review", "links-return", "music-project", "music-unavailable",
                     "music-copied", "forum-post-search"].map {
            folder.appendingPathComponent($0 + ".png")
        }
        let compact = NSSize(width: 334, height: 324)
        let links = LinksPanel(source: library, subject: subject, target: nil)
            .frame(width: compact.width, height: compact.height).background(VaporTheme.panelBg)
            .preferredColorScheme(.dark).environment(\.accessibilityEnabled, true)
        try renderPNG(view: links, to: paths[2], size: compact) { host in
            @MainActor func press(_ id: String) throws {
                let control = try element(in: host, id: "vapor.links." + id, enabled: true)
                guard control.accessibilityPerformPress?() == true else { throw CocoaError(.fileReadCorruptFile) }
            }
            _ = try element(in: host, id: "vapor.links.item." + article, enabled: true)
            _ = try element(in: host, text: "Off")
            try writePNG(host, to: paths[0], size: compact)
            try press("item." + article)
            _ = try element(in: host, id: "vapor.links.review", enabled: true)
            try writePNG(host, to: folder.appendingPathComponent("links-page.png"), size: compact)
            _ = try element(in: host, text: "Page 2 of 2")
            try press("review")
            _ = try element(in: host, id: "vapor.links.cancel", enabled: true)
            _ = try element(in: host, text: "Page 2 of 2")
            try writePNG(host, to: paths[1], size: compact)
            try press("cancel")
            try press("back")
            _ = try element(in: host, text: "Off")
            _ = try element(in: host, id: "vapor.links.item." + article, enabled: true)
            guard activity.attempts == 0 else { throw CocoaError(.fileReadCorruptFile) }
        }

        let wide = NSSize(width: 552, height: 208)
        let music = MusicPanel(source: library, subject: subject, tab: tab) { link in
            activity.copied.append(link)
            return true
        }
        let wideMusic = music
            .frame(width: wide.width, height: wide.height).background(VaporTheme.panelBg)
            .preferredColorScheme(.dark).environment(\.accessibilityEnabled, true)
        try renderPNG(view: wideMusic, to: paths[4], size: wide) { host in
            let load = try element(in: host, id: "vapor.take.load", enabled: true)
            _ = try element(in: host, text: "Anyone with the link can read the score.")
            guard activity.attempts == 0 else { throw CocoaError(.fileReadCorruptFile) }
            try writePNG(host, to: paths[3], size: wide)
            guard load.accessibilityPerformPress?() == true else { throw CocoaError(.fileReadCorruptFile) }
            _ = try element(in: host, text: "Couldn’t verify the WAV. You can save the project or try loading the audio again.")
            _ = try element(in: host, id: "vapor.take.save", enabled: true)
            guard activity.attempts == 1, activity.copied.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        }
        let narrowMusic = music
            .frame(width: compact.width, height: compact.height).background(VaporTheme.panelBg)
            .preferredColorScheme(.dark).environment(\.accessibilityEnabled, true)
        try renderPNG(view: narrowMusic, to: paths[5], size: compact) { host in
            let copy = try element(in: host, id: "vapor.take.copy", enabled: true)
            guard activity.copied.isEmpty, copy.accessibilityPerformPress?() == true else {
                throw CocoaError(.fileReadCorruptFile)
            }
            _ = try element(in: host, text: "Link copied. Anyone with the link can read the score.")
            guard activity.copied == ["https://vapor.town/music/" + score],
                  activity.attempts == 1 else { throw CocoaError(.fileReadCorruptFile) }
        }
        let finder = ForumPostFinder(scope: subject, client: nil, snapshot: .init(), phrase: "creek") { text, meaning in
            guard text == "creek", meaning else { throw CocoaError(.fileReadCorruptFile) }
            let body = Data("""
            {"host_id":"demo","project":"paper","mode":"lexical","partial":true,
             "hits":[{"id":"p","thread_id":"t","title":"Route notes","snippet":"Follow the creek."}]}
            """.utf8)
            return try ForumPostSearch.decode(body, scope: subject, semantic: meaning)
        }
        .frame(width: compact.width, height: compact.height).background(VaporTheme.panelBg)
        .preferredColorScheme(.dark).environment(\.accessibilityEnabled, true)
        try renderPNG(view: finder, to: paths[6], size: compact) { host in
            let meaning = try element(in: host, id: "vapor.forum.meaning", enabled: true)
            guard meaning.accessibilityPerformPress?() == true else { throw CocoaError(.fileReadCorruptFile) }
            let search = try element(in: host, id: "vapor.forum.find", enabled: true)
            guard search.accessibilityPerformPress?() == true else { throw CocoaError(.fileReadCorruptFile) }
            _ = try element(in: host, text: "Text matches only")
            _ = try element(in: host, text: "Partial results")
            _ = try element(in: host, id: "vapor.forum.match.p", enabled: true)
        }
        // spec[verify ui.focus.navigation]
        // Use the same direction lookup as the focused strip. Activate its real
        // buttons through accessibility so the owner's window never takes focus.
        struct Pinned: View {
            let choices: [ConversationPanel.Tab]
            let links: LinksPanel
            let music: MusicPanel
            @State private var selected = "articles"

            var body: some View {
                VStack(spacing: 0) {
                    ConversationTabs(tabs: choices, selected: selected) { selected = $0.id }
                    VaporHairline(subtle: true)
                    if selected == "articles" { links } else { music }
                }
            }
        }
        let tabSize = NSSize(width: 320, height: 372)
        let preview = Pinned(choices: choices, links: LinksPanel(source: library, subject: subject, target: nil), music: music)
            .frame(width: tabSize.width, height: tabSize.height).background(VaporTheme.panelBg)
            .preferredColorScheme(.dark).environment(\.accessibilityEnabled, true)
        let selected = folder.appendingPathComponent("panel-music-tab.png")
        let restored = folder.appendingPathComponent("panel-links-tab.png")
        let attempts = activity.attempts
        let copied = activity.copied
        try renderPNG(view: preview, to: restored, size: tabSize) { host in
            @MainActor func move(_ key: KeyEquivalent, from id: String) throws {
                guard let target = PanelChoice.destination(key, from: id, in: choices.map(\.id),
                                                           axis: .horizontal, rtl: false),
                      target != id else { throw CocoaError(.fileReadCorruptFile) }
                let button = try element(in: host, id: "vapor.panel.tab." + target, enabled: true)
                guard button.accessibilityPerformPress?() == true else { throw CocoaError(.fileReadCorruptFile) }
            }
            _ = try element(in: host, id: "vapor.links.item." + article, enabled: true)
            try move(.rightArrow, from: "articles")
            _ = try element(in: host, id: "vapor.take.load", enabled: true)
            try writePNG(host, to: selected, size: tabSize)
            try move(.leftArrow, from: tab.id)
            _ = try element(in: host, id: "vapor.links.item." + article, enabled: true)
            guard attempts == activity.attempts, copied == activity.copied else { throw CocoaError(.fileReadCorruptFile) }
        }
        return (paths + [selected, restored]).map(\.path) + (try renderLinkSettings(in: folder, subject: subject))
    }

    private static func renderLinkSettings(in folder: URL, subject: FieldSubject) throws -> [String] {
        @MainActor final class Consent {
            var revision = 1
            var scope = "replies"
            var attempts = 0
        }
        let consent = Consent()
        let source = PanelLibrary(links: true, host: "demo", writingPolicy: true) { _, action, _, data in
            if action == .list { return Data(#"{"mode":"lexical","hits":[]}"#.utf8) }
            let body = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            guard body?["host_id"] as? String == "demo", body?["scope"] as? String == "writing" else {
                throw CocoaError(.fileReadCorruptFile)
            }
            if action != .status {
                consent.attempts += 1
                guard body?["revision"] as? Int == consent.revision, action == .on || action == .off else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                consent.revision += 1
                consent.scope = action == .on ? "writing" : "off"
            }
            return try JSONSerialization.data(withJSONObject: ["enabled": consent.scope != "off", "host_id": "demo",
                                                               "scope": consent.scope, "revision": consent.revision])
        }
        let size = NSSize(width: 330, height: 430)
        let reader = LinksPanel(source: source, subject: subject, target: nil)
            .frame(width: size.width, height: size.height).background(VaporTheme.panelBg)
            .preferredColorScheme(.dark).environment(\.accessibilityEnabled, true)
        let existing = folder.appendingPathComponent("links-replies.png")
        let stopped = folder.appendingPathComponent("links-off.png")
        try renderPNG(view: reader, to: stopped, size: size) { host in
            let settings = try element(in: host, text: "Automatic saving", enabled: true)
            guard settings.accessibilityPerformPress?() == true else { throw CocoaError(.userCancelled) }
            let include = try element(in: host, id: "vapor.links.includeWriting", enabled: true)
            _ = try element(in: host, text: "Replies only")
            guard consent.revision == 1 else { throw CocoaError(.fileReadCorruptFile) }
            try writePNG(host, to: existing, size: size)
            do {
                guard include.accessibilityPerformPress?() == true else { throw CocoaError(.userCancelled) }
                _ = try element(in: host, text: "On", excluding: "vapor.links.includeWriting", timeout: .seconds(10))
                guard consent.revision == 2, consent.scope == "writing" else { throw CocoaError(.fileReadCorruptFile) }
                let stop = try element(in: host, id: "vapor.links.automatic", text: "Turn off automatic saving", enabled: true)
                guard stop.accessibilityPerformPress?() == true else { throw CocoaError(.userCancelled) }
                _ = try element(in: host, id: "vapor.links.automatic", text: "Turn on automatic saving", enabled: true, timeout: .seconds(10))
                _ = try element(in: host, text: "Off", timeout: .seconds(10))
            } catch {
                try writePNG(host, to: stopped, size: size)
                throw NSError(domain: "LinkSettingsReplay", code: consent.revision, userInfo: [
                    NSLocalizedDescriptionKey: "Link settings at revision \(consent.revision), \(consent.scope). \(error.localizedDescription)"
                ])
            }
            guard consent.attempts == 2, consent.revision == 3, consent.scope == "off" else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        return [existing.path, stopped.path]
    }
}
#endif
#endif
