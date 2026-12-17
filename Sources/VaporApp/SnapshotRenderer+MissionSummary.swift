// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import AppKit
import SwiftUI
import VaporUI

extension SnapshotRenderer {
    @MainActor @Observable fileprivate final class MissionResultFixture {
        let original = """
        The migration finished on both test Macs. The build opens normally and the saved draft is intact.

        ## Release check

        We still need the production sign-off. May I publish the signed update?
        """
        var summary: String? = "Both Macs passed. May I publish the signed update?"
    }

    // spec[verify summary.mission.replies] spec[verify summary.reader.disclosure]
    static func renderMissionSummary(in folder: URL) throws -> [String] {
        let result = MissionResultFixture()
        struct Reader: View {
            let result: MissionResultFixture
            var body: some View {
                MissionResult(title: "Last result", text: result.original, summary: result.summary)
                    .id(result.original).font(VaporFont.reading(13))
            }
        }
        let paths = ["summary", "original", "withdrawn"].map { folder.appendingPathComponent("mission-" + $0 + ".png") }
        let size = NSSize(width: 320, height: 372)
        let view = Reader(result: result).padding(14)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(VaporTheme.panelBg).foregroundStyle(VaporTheme.ink)
            .preferredColorScheme(.dark).environment(\.accessibilityEnabled, true)
        try renderPNG(view: view, to: paths[2], size: size) { host in
            let control = try element(in: host, id: "vapor.mission.result", enabled: true)
            try rejectChapterText(["Release check", "production sign-off"], in: host)
            try writePNG(host, to: paths[0], size: size)
            guard control.accessibilityPerformPress?() == true else { throw CocoaError(.fileReadCorruptFile) }
            _ = try element(in: host, text: "Release check")
            try writePNG(host, to: paths[1], size: size)
            result.summary = nil
            let collapse = try element(in: host, text: "Collapse result", enabled: true)
            guard collapse.accessibilityPerformPress?() == true else { throw CocoaError(.fileReadCorruptFile) }
            _ = try element(in: host, id: "vapor.mission.result", enabled: true)
            try rejectChapterText(["Both Macs passed", "Collapse result"], in: host)
        }
        return paths.map(\.path)
    }
}
#endif
