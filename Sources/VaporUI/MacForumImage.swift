// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

#if os(macOS)
import CryptoKit
import SwiftUI
import UniformTypeIdentifiers
import VaporMacCore

package extension EnvironmentValues {
    @Entry var macForumImages: MacForumImageAccess?
}

/// A pinned post can describe a file. Only the person reading that exact
/// session can ask the local host for a preview. No file path leaves the host.
package struct MacForumImageAccess: Sendable {
    let subject: FieldSubject
    let record: FieldQuoteRecord
    let generation: UInt64
    let visit: UInt64
    let current: @MainActor @Sendable () -> Bool
    private let read: NearbyFilePreview.Publisher.Read

    package init(subject: FieldSubject, record: FieldQuoteRecord, generation: UInt64, visit: UInt64,
                 current: @escaping @MainActor @Sendable () -> Bool,
                 read: @escaping NearbyFilePreview.Publisher.Read) {
        self.subject = subject
        self.record = record
        self.generation = generation
        self.visit = visit
        self.current = current
        self.read = read
    }

    @MainActor private func block(_ image: ForumImage, _ index: Int?, while selected: () -> Bool) async throws -> Data {
        guard subject.kind == .session, !Task.isCancelled, selected(), current(),
              let file = NearbyFilePreview.Selection(file: image.file, mime: image.mime,
                                                      bytes: image.bytes, sha256: image.sha256)
        else { throw CancellationError() }
        let data = try await read(file, index)
        guard !Task.isCancelled, selected(), current() else { throw CancellationError() }
        return data
    }

    @MainActor func check(_ image: ForumImage, while selected: () -> Bool) async throws {
        guard try await block(image, nil, while: selected).isEmpty else { throw CocoaError(.fileReadCorruptFile) }
    }

    // spec[impl forum.page.rich] spec[impl markdown.remote.no-fetch]
    @MainActor func load(_ image: ForumImage, while selected: () -> Bool) async throws -> CGImage {
        try await check(image, while: selected)
        var bytes = Data()
        bytes.reserveCapacity(image.bytes)
        while bytes.count < image.bytes {
            let size = NearbyFilePreview.blockSize
            let chunk = try await block(image, bytes.count / size, while: selected)
            guard chunk.count == min(size, image.bytes - bytes.count) else { throw CocoaError(.fileReadCorruptFile) }
            bytes.append(chunk)
        }
        guard let result = await Self.decode(bytes, sha256: image.sha256) else { throw CocoaError(.fileReadCorruptFile) }
        // The grant or underlying file may have changed during the decode.
        try await check(image, while: selected)
        return result
    }

    @concurrent private static func decode(_ bytes: Data, sha256: String) async -> CGImage? {
        guard !Task.isCancelled, bytes.starts(with: [137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82]),
              bytes.suffix(12).elementsEqual([0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130]),
              SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == sha256
        else { return nil }
        return PanelFile.thumbnail(bytes, types: [UTType.png.identifier], pixelLimit: 16_777_216)
    }
}

/// A single open image per panel. A replacement post, even in the same
/// thread, ends the previous visit. Returning never resumes the read.
extension FieldForumReading {
    func imagePreview(_ access: MacForumImageAccess?, selected: @escaping @MainActor () -> Bool) -> ForumImagePreview? {
        guard let access, subject.kind == .session, access.subject == subject, access.record == record,
              mode == .local(.defaultLocal), snapshot != nil, let thread,
              tab == nil || tab?.app == .forum else { return nil }
        let page = imagePage
        let tab = self.tab
        return { [self] image in
            AnyView(MacForumImageCard(image: image, access: access, reading: self) {
                selected() && !self.folded && !self.choosingApp && self.tab == tab
                    && self.imagePage == page && SessionIdentity.same(self.thread, thread)
                    && self.record == access.record
            }.id(MacForumImageCard.ID(generation: access.generation, visit: access.visit,
                                       page: page, file: image.file, digest: image.sha256)))
        }
    }
}

private struct MacForumImageCard: View {
    struct ID: Hashable {
        let generation, visit, page: UInt64
        let file, digest: String
    }

    let image: ForumImage
    let access: MacForumImageAccess
    let reading: FieldForumReading
    let selected: @MainActor () -> Bool
    @Environment(\.scenePhase) private var scene
    @State private var request: UUID?
    @State private var picture: CGImage?
    @State private var failed = false

    private var current: Bool {
        scene == .active && selected() && access.current()
    }

    private func active(_ ticket: UUID) -> Bool {
        request == ticket && reading.openImage == ticket && current
    }

    private func stop() {
        if let request, reading.openImage == request { reading.openImage = nil }
        request = nil
        picture = nil
        failed = false
    }

    var body: some View {
        let ticket = request.flatMap { active($0) ? $0 : nil }
        let open = ticket != nil && !failed
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: image.alt)
                .font(VaporFont.reading(13)).foregroundStyle(VaporTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button(open ? (picture == nil ? "Cancel" : "Hide image") : (failed ? "Try again" : "Show image")) {
                    if open { stop(); return }
                    guard current else { return }
                    let next = UUID()
                    picture = nil
                    failed = false
                    request = next
                    reading.openImage = next
                }
                .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
                .disabled(!current)
                .fixedSize()
                .accessibilityIdentifier("vapor.forum.image.toggle")
                Text(verbatim: "PNG · " + ByteCountFormatter.string(fromByteCount: Int64(image.bytes), countStyle: .file))
                    .font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
            }
            if ticket != nil {
                if let picture {
                    Image(decorative: picture, scale: 1).resizable().scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: 240, alignment: .leading)
                        .accessibilityHidden(true)
                } else if failed {
                    Text("Image unavailable. Check that this session still has access in Files.")
                        .font(VaporFont.reading(12)).foregroundStyle(VaporTheme.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .onDisappear { stop() }
        .onChange(of: ticket) { _, next in if next == nil { stop() } }
        .task(id: ticket) {
            guard let ticket else { return }
            do {
                let result = try await access.load(image) { active(ticket) }
                guard !Task.isCancelled, active(ticket) else { return }
                picture = result
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(15))
                    try await access.check(image) { active(ticket) }
                }
            } catch {
                guard !Task.isCancelled, active(ticket) else { return }
                picture = nil
                failed = true
            }
        }
    }
}
#endif
