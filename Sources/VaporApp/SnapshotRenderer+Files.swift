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
    static func renderFiles(in folder: URL) throws -> [String] {
        let subject = FieldSubject(kind: .session, id: "review", host: "demo", project: "paper")
        let first = "f_" + String(repeating: "1", count: 26)
        let second = "f_" + String(repeating: "2", count: 26)
        let content = Data("Walkthrough · Thursday\n\nCheck the north trail before the rain.\nTake the bridge on the way back.".utf8)
        let hash = SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined()
        let row = """
        {"id":"\(first)","name":"Field notes.txt","bytes":\(content.count),"sha256":"\(hash)","mime":"text/plain"}
        """
        let removed = """
        {"id":"\(second)","name":"Route.pdf","bytes":315000,"sha256":"\(hash)","mime":"application/pdf"}
        """
        let library = PanelLibrary(links: false) { scope, action, id, _ in
            guard scope == subject else { throw CancellationError() }
            switch action {
            case .files where id == nil: return Data("{\"files\":[\(row),\(removed)]}".utf8)
            case .meta where id == first: return Data(row.utf8)
            case .cat where id == first: return content
            case .meta where id == second: throw CocoaError(.fileNoSuchFile)
            default: throw CancellationError()
            }
        }
        let compact = NSSize(width: 324, height: 246)
        let paths = ["files-library", "files-text", "files-unavailable", "files-return"].map {
            folder.appendingPathComponent($0 + ".png")
        }
        let files = FilesPanel(source: library, subject: subject, target: nil)
            .frame(width: compact.width, height: compact.height).background(VaporTheme.panelBg)
            .preferredColorScheme(.dark).environment(\.accessibilityEnabled, true)
        try renderPNG(view: files, to: paths[3], size: compact) { host in
            @MainActor func press(_ id: String) throws {
                let control = try element(in: host, id: "vapor.files." + id, enabled: true)
                guard control.accessibilityPerformPress?() == true else { throw CocoaError(.fileReadCorruptFile) }
            }
            _ = try element(in: host, id: "vapor.files.item." + first, enabled: true)
            try writePNG(host, to: paths[0], size: compact)
            try press("item." + first)
            _ = try element(in: host, id: "vapor.files.back", enabled: true)
            _ = try element(in: host, text: "Field notes.txt")
            try writePNG(host, to: paths[1], size: compact)
            try press("back")
            try press("item." + second)
            _ = try element(in: host, id: "vapor.files.failed")
            try writePNG(host, to: paths[2], size: compact)
            try press("back")
            _ = try element(in: host, id: "vapor.files.item." + first, enabled: true)
        }
        return paths.map(\.path)
    }
}
#endif
#endif
