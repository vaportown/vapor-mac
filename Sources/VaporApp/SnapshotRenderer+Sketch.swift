// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if DEBUG
import AppKit
import SwiftUI
import VaporUI

extension SnapshotRenderer {
    static func renderForumSketch(in folder: URL) throws -> [String] {
        let drawing = """
        {"layout":"sketch","id":"notes","width":740,"height":218,"ariaLabel":"Review the draft before saving it to a session.",
        "items":[{"kind":"box","x":44,"y":54,"width":214,"height":90,"copies":2,"text":"Draft"},
        {"kind":"arrow","points":[[284,99],[430,99]]},
        {"kind":"label","x":356,"y":58,"size":26,"text":"Review"},
        {"kind":"pill","x":462,"y":54,"width":245,"height":90,"color":"purple","text":"Notes"}]}
        """
        let page = """
        ## Meeting notes

        ```vapor-sketch
        \(drawing)
        ```
        """
        let paths = ["drawing", "source", "recovered", "attachment", "attachment-source"].map {
            folder.appendingPathComponent("sketch-" + $0 + ".png")
        }
        let size = NSSize(width: 516, height: 420)
        let view = VaporMarkdown(page).padding(16)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(VaporTheme.panelBg).preferredColorScheme(.dark).environment(\.accessibilityEnabled, true)
        try renderPNG(view: view, to: paths[2], size: size) { host in
            @MainActor func toggle() throws {
                let button = try element(in: host, id: "vapor.sketch.source", enabled: true)
                guard button.accessibilityPerformPress?() == true else { throw CocoaError(.fileReadCorruptFile) }
            }
            _ = try element(in: host, id: "vapor.sketch.zoom", enabled: true)
            try writePNG(host, to: paths[0], size: size)
            try toggle()
            _ = try element(in: host, text: "Drawing")
            try writePNG(host, to: paths[1], size: size)
            try toggle()
            _ = try element(in: host, id: "vapor.sketch.zoom", enabled: true)
        }
        let narrow = NSSize(width: 320, height: 292)
        for (index, source) in [drawing, "flowchart LR\n    Draft --> Review --> Notes"].enumerated() {
            let attachment = VStack(alignment: .leading, spacing: 8) {
                Text("Saving a meeting").font(VaporFont.bold(13))
                AttachmentDiagram(source: source)
            }
            .padding(12).frame(width: narrow.width, height: narrow.height, alignment: .topLeading)
            .background(VaporTheme.panelBg).preferredColorScheme(.dark).environment(\.accessibilityEnabled, true)
            try renderPNG(view: attachment, to: paths[index + 3], size: narrow) { host in
                if index == 0 {
                    _ = try element(in: host, id: "vapor.sketch.source", enabled: true)
                    _ = try element(in: host, id: "vapor.sketch.zoom", enabled: true)
                } else {
                    _ = try element(in: host, text: "Diagram source")
                }
            }
        }
        return paths.map(\.path)
    }
}
#endif
