// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Combine
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import Observation
import os
import SwiftUI
import VaporMacCore
import VaporML
import WebKit

// MARK: - Content-Addressed Decoded `CGImage` Icon Cache

public struct VaporBlobSource: Sendable {
    public let client: VaporClient
    public let hostId: String?
    public init(client: VaporClient, hostId: String?) { self.client = client; self.hostId = hostId }
}
private struct VaporBlobSourceKey: EnvironmentKey {
    static let defaultValue: VaporBlobSource? = nil
}
public extension EnvironmentValues {
    var vaporBlobSource: VaporBlobSource? {
        get { self[VaporBlobSourceKey.self] }
        set { self[VaporBlobSourceKey.self] = newValue }
    }
}

private actor VaporBlobImageCache {
    static let shared = VaporBlobImageCache()
    private let images = NSCache<NSString, CGImage>()

    init() { images.countLimit = 512 }

    private func replicatedIcon(_ digest: String, source: VaporBlobSource) async -> Data? {
        #if os(iOS)
        guard source.hostId == nil, let workspace = try? PairedOfflineWorkspace.open(for: source.client.mode),
              let bytes = try? await workspace.icon(sha256: digest, hostId: source.hostId),
              bytes.count <= 128 * 1024, ModelArtifactStore.sha256Hex(bytes) == digest else { return nil }
        return bytes
        #else
        return nil
        #endif
    }

    func image(hash: String, source: VaporBlobSource?) async -> CGImage? {
        let digest = hash.hasPrefix("sha256:") ? String(hash.dropFirst(7)) : hash
        guard digest.utf8.count == 64, digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let source else { return nil }
        let scope = VaporPrivateBlobScope.directoryName(mode: source.client.mode, hostId: source.hostId)
        let key = (scope + "/" + digest) as NSString
        if let hit = images.object(forKey: key) { return hit }
        let store = ModelArtifactStore(blobsRootURL: ModelArtifactStore.shared.blobsRootURL
            .appendingPathComponent("private-icons", isDirectory: true).appendingPathComponent(scope, isDirectory: true))
        let bytes: Data
        if let local = store.loadBlob(sha256: digest) {
            bytes = local
        } else if let replicated = await replicatedIcon(digest, source: source) {
            bytes = replicated
        } else if let remote = try? await source.client.fetchBlob(sha256: digest, hostId: source.hostId),
                  remote.count <= 1_048_576, ModelArtifactStore.sha256Hex(remote) == digest {
            bytes = remote
            _ = try? store.storeBlob(remote, expectedSha256: digest)
        } else { return nil }
        guard let image = CGImageSourceCreateWithData(bytes as CFData, nil),
              let result = CGImageSourceCreateThumbnailAtIndex(image, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 256,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        images.setObject(result, forKey: key)
        return result
    }
}

// MARK: - Shared Task Status Mark View (Cross-Platform macOS + iOS)

public struct VaporTaskMarkView: View {
    public let mark: TaskMark
    public var scale: CGFloat = 1

    public init(mark: TaskMark, scale: CGFloat = 1) {
        self.mark = mark
        self.scale = scale
    }

    public var body: some View {
        switch mark {
        case .needsYou:
            VaporGlyphIcon(glyph: .warning, size: 13 * scale).foregroundStyle(VaporTheme.warn)
        case .launching:
            VaporGlyphIcon(glyph: .stateLaunching, size: 11 * scale).foregroundStyle(VaporTheme.inkMuted)
        case .working:
            VaporGlyphIcon(glyph: .stateWorking, size: 11 * scale).foregroundStyle(VaporTheme.rexBlue)
        case .ready:
            VaporGlyphIcon(glyph: .stateReady, size: 11 * scale).foregroundStyle(VaporTheme.ok)
        case .done:
            VaporGlyphIcon(glyph: .check, size: 12 * scale).foregroundStyle(VaporTheme.inkSubtle)
        case .failed:
            VaporGlyphIcon(glyph: .error, size: 12 * scale).foregroundStyle(VaporTheme.err)
        }
    }

    public static func dotColor(for mark: TaskMark) -> Color {
        switch mark {
        case .needsYou: return VaporTheme.warn
        case .launching: return VaporTheme.inkMuted
        case .working: return VaporTheme.rexBlue
        case .ready: return VaporTheme.ok
        case .done: return VaporTheme.inkSubtle
        case .failed: return VaporTheme.err
        }
    }

    public static func spokenState(_ mark: TaskMark) -> String {
        switch mark {
        case .needsYou: return "Needs you"
        case .launching: return "Launching"
        case .working: return "Working"
        case .ready: return "Ready"
        case .done: return "Finished"
        case .failed: return "Failed"
        }
    }
}

// MARK: - Plugin image tile with a status badge

public struct VaporIconTileView: View {
    @Environment(\.vaporBlobSource) private var source
    struct ImageRequest: Hashable {
        let hash: String
        let mode: RelayConnectionMode?
        let host: Data?

        init(hash: String, mode: RelayConnectionMode?, host: String?) {
            self.hash = hash
            self.mode = mode
            self.host = host.map { Data($0.utf8) }
        }
    }
    @State private var image: CGImage?
    @State private var loadedRequest: ImageRequest?
    public let sha256: String
    let fallbackGlyph: String?
    let accentHex: String?
    public var sizePt: CGFloat = 18
    public var cornerRadiusPt: CGFloat = 4.5
    public var statusMark: TaskMark?
    public var fallbackSeed: String?
    public var providerSlot: Int = 1

    public init(
        sha256: String,
        sizePt: CGFloat = 18,
        cornerRadiusPt: CGFloat = 4.5,
        statusMark: TaskMark? = nil,
        fallbackSeed: String? = nil,
        providerSlot: Int = 1,
        fallbackGlyph: String? = nil,
        accentHex: String? = nil
    ) {
        self.sha256 = sha256
        self.fallbackGlyph = fallbackGlyph
        self.accentHex = accentHex
        self.sizePt = sizePt
        self.cornerRadiusPt = cornerRadiusPt
        self.statusMark = statusMark
        self.fallbackSeed = fallbackSeed
        self.providerSlot = providerSlot
    }

    public var body: some View {
        let request = ImageRequest(hash: sha256, mode: source?.client.mode, host: source?.hostId)
        let shape = RoundedRectangle(cornerRadius: cornerRadiusPt, style: .continuous)
        ZStack(alignment: .bottomTrailing) {
            if loadedRequest == request, let cgImg = image {
                Image(decorative: cgImg, scale: 2.0)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
                    .frame(width: sizePt, height: sizePt)
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(VaporTheme.panelRim, lineWidth: 0.5))
            } else {
                let tint = accentHex.map(VaporCanvas2DView.parseHex)
                    ?? VaporTheme.color(for: ProviderPaletteSlot(rawValue: providerSlot) ?? .slot1Claude)
                shape
                    .fill(VaporTheme.fieldBg)
                    .frame(width: sizePt, height: sizePt)
                    .overlay {
                        Group {
                            if let fallbackGlyph {
                                Text(fallbackGlyph).font(VaporFont.hostRegular(sizePt * 0.72))
                            } else {
                                VaporGlyphIcon(glyph: .sparkle, size: sizePt * 0.72)
                            }
                        }
                        .foregroundStyle(tint)
                        .accessibilityHidden(true)
                    }
                    .overlay(shape.strokeBorder(tint.opacity(0.36), lineWidth: 0.5))
            }

            if let statusMark {
                Circle()
                    .fill(VaporTaskMarkView.dotColor(for: statusMark))
                    .frame(width: max(5.5, sizePt * 0.34), height: max(5.5, sizePt * 0.34))
                    .overlay(
                        Circle()
                            .strokeBorder(VaporTheme.panelBg, lineWidth: 1.25)
                    )
                    .offset(x: 1.5, y: 1.5)
            }
        }
        .frame(width: sizePt, height: sizePt)
        .task(id: request) {
            image = nil
            let loaded = await VaporBlobImageCache.shared.image(hash: sha256, source: source)
            if !Task.isCancelled {
                loadedRequest = request
                image = loaded
            }
        }
    }
}

// MARK: - Declarative `VaporSlotRenderer` (Native + Tier-3 Isolated `vapor-plugin://` WKWebView)

public struct VaporSlotRenderer<DefaultContent: View>: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    public let node: VaporViewNode
    public var fallbackSeed: String?
    public var providerSlot: Int
    public var onAction: (@MainActor (String) -> Void)?
    var detailActions: SessionDetailActions?
    @ViewBuilder public let defaultContent: () -> DefaultContent

    public init(
        node: VaporViewNode,
        fallbackSeed: String? = nil,
        providerSlot: Int = 1,
        onAction: (@MainActor (String) -> Void)? = nil,
        @ViewBuilder defaultContent: @escaping () -> DefaultContent
    ) {
        self.node = node
        self.fallbackSeed = fallbackSeed
        self.providerSlot = providerSlot
        self.onAction = onAction
        self.defaultContent = defaultContent
    }

    func rendering(_ node: VaporViewNode) -> Self {
        var child = Self(node: node, fallbackSeed: fallbackSeed, providerSlot: providerSlot,
                         onAction: onAction, defaultContent: defaultContent)
        child.detailActions = detailActions
        return child
    }

    @ViewBuilder
    private func actionButton(_ label: String, id: String, variant: VaporButtonVariant) -> some View {
        if let reason = detailActions?.unavailableReason(for: id) {
            Text(verbatim: "\(reason) · \(label)")
                .font(VaporFont.regular(12))
                .foregroundStyle(VaporTheme.inkMuted)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(Text(verbatim: "\(label). \(reason)"))
        } else {
            Button(label) { onAction?(id) }
                .buttonStyle(VaporActionButtonStyle(variant: variant, compact: true))
        }
    }

    public var body: some View {
        switch node {
        case .defaultSlot:
            defaultContent()

        case .sessionAvatar(let id, let size, let status):
            VaporSlotRenderer<EmptyView>.sessionAvatar(id: id, size: size, status: status)

        case .iconTile(let sha256, let sizePt, let cornerRadiusPt, let statusMark, let wraps, let glyph, let accent, let child):
            VaporIconTileView(
                sha256: sha256,
                sizePt: CGFloat(sizePt),
                cornerRadiusPt: CGFloat(cornerRadiusPt),
                statusMark: statusMark,
                fallbackSeed: fallbackSeed,
                providerSlot: providerSlot,
                fallbackGlyph: glyph,
                accentHex: accent
            )
            .overlay(alignment: .bottomTrailing) {
                if let child {
                    rendering(child)
                } else if wraps && statusMark == nil {
                    defaultContent()
                }
            }

        case .badgePill(let text, let tone, _):
            VaporMonoChip(text: text, tint: Self.color(for: tone))

        case .stack(let axis, let spacingPt, let children):
            switch axis {
            case .horizontal:
                HStack(spacing: CGFloat(spacingPt)) {
                    ForEach(Array(children.enumerated()), id: \.offset) { _, child in
                        rendering(child)
                    }
                }
            case .vertical:
                VStack(alignment: .leading, spacing: CGFloat(spacingPt)) {
                    ForEach(Array(children.enumerated()), id: \.offset) { _, child in
                        rendering(child)
                    }
                }
            }

        case .sectionList(let sections):
            VStack(alignment: .leading, spacing: 10) {
                ForEach(sections) { section in
                    VStack(alignment: .leading, spacing: 6) {
                        VaporSectionHeader(
                            section.title,
                            dotColor: section.dotTone.flatMap(Self.color(for:))
                        )
                        ForEach(Array(section.rows.enumerated()), id: \.offset) { _, row in
                            rendering(row)
                            .modifier(ForumIndexRow(row: row))
                        }
                    }
                }
            }

        case .threadView(let thread, let posts, let questions, let decisions):
            VaporForumThreadNodeView(
                thread: thread,
                posts: posts,
                questions: questions,
                decisions: decisions,
                onAction: detailActions == nil ? onAction : nil
            )

        // spec[impl field.forum.discussions] spec[impl markdown.rich.shared]
        case .forumEntry(let title, let body, let byline):
            VStack(alignment: .leading, spacing: 4) {
                VaporMarkdown(title, size: 13, isTitle: true).accessibilityAddTraits(.isHeader)
                if let body, !body.isEmpty { VaporMarkdown(body) }
                if let byline, !byline.isEmpty {
                    Text(verbatim: byline).font(VaporFont.regular(11)).foregroundStyle(VaporTheme.inkMuted)
                }
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(VaporTheme.fieldBg, in: RoundedRectangle(cornerRadius: 8))

        case .keyValueCard(let title, let rows):
            VStack(alignment: .leading, spacing: 6) {
                if let title, !title.isEmpty {
                    Text(title.uppercased())
                        .font(VaporFont.regular(10))
                        .tracking(0.8)
                        .foregroundStyle(contrast == .increased ? VaporTheme.ink : VaporTheme.secondaryInk)
                }
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(rows) { row in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(row.label)
                                .font(VaporFont.regular(11))
                                .foregroundStyle(contrast == .increased ? VaporTheme.ink : VaporTheme.secondaryInk)
                                .frame(width: 84, alignment: .leading)
                            Group {
                                if MarkdownWebLink(row.value) != nil {
                                    VaporMarkdownPreview(row.value, size: 11.5, role: .title)
                                } else {
                                    Text(verbatim: row.value).font(VaporFont.regular(11.5))
                                }
                            }
                            .foregroundStyle(VaporTheme.ink.opacity(0.9))
                            .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 5)
                        if row.id != rows.last?.id {
                            VaporHairline(subtle: true)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(VaporTheme.fieldBg)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(VaporTheme.ruleSubtle, lineWidth: 0.5)
                )
            }

        case .statusBanner(let tone, let title, let message, let actionLabel, let actionId):
            let tint = Self.color(for: tone) ?? VaporTheme.inkMuted
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Circle().fill(tint).frame(width: 6, height: 6)
                    VaporMarkdownPreview(title, size: 12, role: .heading, ink: tone == .neutral ? VaporTheme.ink : tint)
                        .lineLimit(3)
                        .foregroundStyle(tone == .neutral ? VaporTheme.ink : tint)
                }
                Group {
                    if actionId?.hasPrefix("forum.question.") == true {
                        VaporMarkdownPreview(message, size: 11.5, ink: VaporTheme.inkMuted).lineLimit(3)
                    } else {
                        VaporMarkdown(message, size: 11.5, ink: VaporTheme.inkMuted)
                    }
                }
                .foregroundStyle(VaporTheme.inkMuted)
                .fixedSize(horizontal: false, vertical: true)

                if let actionLabel, let actionId {
                    actionButton(actionLabel, id: actionId, variant: tone == .warn ? .inverted : .secondary)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(tone == .warn ? VaporTheme.warn.opacity(0.10) : VaporTheme.calloutBg)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(tone == .warn ? VaporTheme.warn.opacity(0.32) : VaporTheme.ruleSubtle, lineWidth: 0.5)
            )

        case .actionButton(let id, let label, let variant, _):
            let styleVariant: VaporButtonVariant = switch variant {
            case "inverted": .inverted
            case "accent": .accent
            case "destructive": .destructive
            default: .secondary
            }
            actionButton(label, id: id, variant: styleVariant)

        case .canvas2D(let widthPt, let heightPt, let commands):
            VaporCanvas2DView(widthPt: CGFloat(widthPt), heightPt: CGFloat(heightPt), commands: commands)

        case .isolatedWebSurface(let pluginId, let title, let html, let heightPt):
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    VaporGlyphIcon(glyph: .plug, size: 11).foregroundStyle(VaporTheme.inkSubtle)
                    Text(title)
                        .font(VaporFont.regular(11))
                        .foregroundStyle(VaporTheme.inkMuted)
                    Spacer()
                    VaporMonoChip(text: "sandboxed")
                }
                VaporIsolatedPluginWebView(document: VaporPluginDocument(id: pluginId, html: html),
                    theme: VaporPluginPanelTheme(palette: VaporAppearanceModel.shared.preference.palette,
                                                 dark: scheme == .dark, increasedContrast: contrast == .increased))
                    .preference(key: VaporNestedScrollKey.self, value: true)
                    .frame(height: CGFloat(heightPt))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(VaporTheme.rule, lineWidth: 0.5)
                    )
            }
        }
    }

    public static func color(for tone: VaporBadgeTone) -> Color? {
        switch tone {
        case .neutral: return nil
        case .accent: return VaporTheme.accent
        case .ok: return VaporTheme.ok
        case .warn: return VaporTheme.warn
        case .err: return VaporTheme.err
        case .rexBlue: return VaporTheme.rexBlue
        }
    }
}

extension VaporSlotRenderer where DefaultContent == EmptyView {
    /// Build the pattern from the ID bytes before SwiftUI compares the views.
    package static func sessionAvatar(id: String, size: Double, status: TaskMark, topic: Int? = nil,
                                      projectSlot: Int? = nil) -> some View {
        let project = topic == nil ? VaporProjectChip.tint(slot: projectSlot, scheme: .dark, contrast: .standard) : nil
        return ZStack(alignment: .bottomTrailing) {
            VaporEntityAvatar(.session, id: id, size: CGFloat(size), topic: topic, tint: project)
            Circle().fill(VaporTaskMarkView.dotColor(for: status))
                .frame(width: size * 0.34, height: size * 0.34)
                .overlay(Circle().strokeBorder(VaporTheme.panelBg, lineWidth: 1.25))
                .offset(x: 1.5, y: 1.5)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(VaporTaskMarkView.spokenState(status))
    }
}

public extension VaporSlotRenderer where DefaultContent == EmptyView {
    init(
        node: VaporViewNode,
        fallbackSeed: String? = nil,
        providerSlot: Int = 1,
        onAction: (@MainActor (String) -> Void)? = nil
    ) {
        self.init(
            node: node,
            fallbackSeed: fallbackSeed,
            providerSlot: providerSlot,
            onAction: onAction
        ) {
            EmptyView()
        }
    }
}

// MARK: - Declarative `Forum` Thread Card & Post View

private struct VaporForumThreadNodeView: View {
    let thread: ForumThread
    let posts: [ForumPost]
    let questions: [ForumQuestion]
    let decisions: [ForumDecision]
    let onAction: (@MainActor (String) -> Void)?
    #if os(iOS)
    @Environment(\.savedForumFilter) private var filter
    #endif

    var body: some View {
        if let onAction {
            FieldPageButton {
                onAction("forum.thread.\(thread.id)")
            } label: { preview }
            .buttonStyle(.plain)
            .accessibilityIdentifier("vapor.forum.thread.\(thread.id)")
        } else {
            preview
        }
    }

    private var preview: some View {
        let unansweredCount = questions.filter(\.isUnansweredOwnerQuestion).count
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        #if os(iOS)
        let latest = SavedForumMatches(posts: posts, filter: filter)?.preview ?? posts.last
        #else
        let latest = posts.last
        #endif

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                VaporMarkdownPreview(thread.title, size: 14, role: .heading)
                    .foregroundStyle(VaporTheme.ink)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if thread.status != "open" { VaporMonoChip(text: thread.status) }
                if onAction != nil {
                    VaporGlyphIcon(glyph: .chevronRight, size: 15)
                        .foregroundStyle(VaporTheme.inkMuted).accessibilityHidden(true)
                }
            }
            if let latest {
                ForumPostBody(source: latest.bodyMd, preview: true)
                    .font(VaporFont.reading(13))
                    .foregroundStyle(VaporTheme.ink)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 6) {
                Text(verbatim: thread.project).foregroundStyle(VaporTheme.accent)
                Text("· \(latest?.authorLabel ?? thread.authorLabel)")
                    .foregroundStyle(VaporTheme.inkMuted)
                if unansweredCount > 0 {
                    VaporMonoChip(text: "\(unansweredCount) needs you", tint: VaporTheme.warn)
                }
            }
            .font(VaporFont.regular(11))
            .lineLimit(1)

            if !decisions.isEmpty {
                VaporHairline(subtle: true)
                ForEach(decisions.prefix(3)) { dec in
                    HStack(spacing: 6) {
                        VaporGlyphIcon(glyph: .check, size: 11).foregroundStyle(VaporTheme.ok)
                        VStack(alignment: .leading, spacing: 2) {
                            VaporMarkdownPreview(dec.title, size: 11, role: .heading).lineLimit(1)
                            VaporMarkdownPreview(dec.rationale, size: 11, ink: VaporTheme.inkMuted)
                                .foregroundStyle(VaporTheme.inkMuted).lineLimit(2)
                        }
                    }
                }
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(shape.fill(unansweredCount > 0 ? VaporTheme.warn.opacity(0.08) : VaporTheme.fieldBg))
        .overlay(
            shape.strokeBorder(
                unansweredCount > 0 ? VaporTheme.warn.opacity(0.30) : VaporTheme.ruleSubtle,
                lineWidth: 0.5
            )
        )
        .contentShape(shape)
    }
}

// MARK: - `SwiftUI.Canvas` 2D Renderer

private struct VaporCanvas2DView: View {
    let widthPt: CGFloat
    let heightPt: CGFloat
    let commands: [VaporCanvasCommand]

    var body: some View {
        Canvas { ctx, size in
            for cmd in commands {
                switch cmd {
                case .clear(let hex):
                    ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Self.parseHex(hex)))
                case .line(let x1, let y1, let x2, let y2, let strokeHex, let lw):
                    var p = Path()
                    p.move(to: CGPoint(x: x1, y: y1))
                    p.addLine(to: CGPoint(x: x2, y: y2))
                    ctx.stroke(p, with: .color(Self.parseHex(strokeHex)), lineWidth: CGFloat(lw))
                case .circle(let cx, let cy, let r, let fillHex, let strokeHex, let lw):
                    let rect = CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2)
                    let p = Path(ellipseIn: rect)
                    if let fillHex { ctx.fill(p, with: .color(Self.parseHex(fillHex))) }
                    if let strokeHex { ctx.stroke(p, with: .color(Self.parseHex(strokeHex)), lineWidth: CGFloat(lw)) }
                case .roundedRect(let x, let y, let w, let h, let radius, let fillHex, let strokeHex):
                    let p = Path(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerRadius: CGFloat(radius))
                    if let fillHex { ctx.fill(p, with: .color(Self.parseHex(fillHex))) }
                    if let strokeHex { ctx.stroke(p, with: .color(Self.parseHex(strokeHex)), lineWidth: 1) }
                case .cubicCurve(let x0, let y0, let cx1, let cy1, let cx2, let cy2, let x1, let y1, let strokeHex, let lw):
                    var p = Path()
                    p.move(to: CGPoint(x: x0, y: y0))
                    p.addCurve(
                        to: CGPoint(x: x1, y: y1),
                        control1: CGPoint(x: cx1, y: cy1),
                        control2: CGPoint(x: cx2, y: cy2)
                    )
                    ctx.stroke(p, with: .color(Self.parseHex(strokeHex)), lineWidth: CGFloat(lw))
                }
            }
        }
        .frame(width: widthPt, height: heightPt)
    }

    fileprivate static func parseHex(_ hex: String) -> Color {
        let clean = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var val: UInt64 = 0
        Scanner(string: clean).scanHexInt64(&val)
        switch clean.count {
        case 6:
            return Color(
                red: Double((val >> 16) & 0xFF) / 255.0,
                green: Double((val >> 8) & 0xFF) / 255.0,
                blue: Double(val & 0xFF) / 255.0
            )
        case 8:
            return Color(
                red: Double((val >> 24) & 0xFF) / 255.0,
                green: Double((val >> 16) & 0xFF) / 255.0,
                blue: Double((val >> 8) & 0xFF) / 255.0,
                opacity: Double(val & 0xFF) / 255.0
            )
        default:
            return VaporTheme.accent
        }
    }
}

// MARK: - Tier-3 Isolated `WKWebView` (`WKWebsiteDataStore.nonPersistent()` + `vapor-plugin://` + `connect-src 'none'`)

/// The guest receives only presentation colors. Authored styles can override these defaults.
struct VaporPluginPanelTheme: Equatable {
    let palette: VaporPalette
    let dark: Bool
    let increasedContrast: Bool

    var stylesheet: String {
        let colors = palette.spec(dark: dark)
        func hex(_ value: UInt32) -> String { String(format: "#%06x", value) }
        return """
        :root {
          color-scheme: \(dark ? "dark" : "light");
          --vapor-surface-panel: \(hex(colors.black)); --vapor-surface-field: \(hex(colors.dark));
          --vapor-ink-primary: \(hex(colors.ink)); --vapor-ink-secondary: \(hex(increasedContrast ? colors.ink : colors.inkMuted));
          --vapor-accent: \(hex(colors.accent)); --vapor-accent-ink: \(hex(colors.accentInk));
          --vapor-status-success: \(hex(colors.ok)); --vapor-status-warning: \(hex(colors.warn)); --vapor-status-error: \(hex(colors.err));
          --panel: var(--vapor-surface-panel); --field: var(--vapor-surface-field);
          --ink: var(--vapor-ink-primary); --accent: var(--vapor-accent);
        }
        """
    }
}

@MainActor
public final class VaporPluginSchemeHandler: NSObject, WKURLSchemeHandler, WKNavigationDelegate, WKUIDelegate {
    public static let scheme = "vapor-plugin"
    public static let strictCSP = "default-src 'none'; style-src 'unsafe-inline'; img-src data:; script-src 'unsafe-inline'; connect-src 'none'; frame-src 'none'; object-src 'none'; form-action 'none'; base-uri 'none'; sandbox allow-scripts"

    private var documentURL: URL?
    private var document: VaporPluginDocument?
    private var theme: VaporPluginPanelTheme?
    private var servedTheme: VaporPluginPanelTheme?

    fileprivate func load(_ requested: VaporPluginDocument, theme: VaporPluginPanelTheme, in webView: WKWebView) {
        self.theme = theme
        if document == requested {
            if !webView.isLoading { applyCurrentTheme(to: webView) }
            return
        }
        servedTheme = nil
        let digest = { (string: String) in
            SHA256.hash(data: Data(string.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = "p-" + digest(requested.id)
        components.path = "/" + digest(requested.html) + ".html"
        guard let url = components.url else { return }
        webView.stopLoading()
        documentURL = url
        document = requested
        webView.load(URLRequest(url: url))
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        applyCurrentTheme(to: webView)
    }

    private func applyCurrentTheme(to webView: WKWebView) {
        guard let theme, theme != servedTheme, let documentURL, webView.url == documentURL else { return }
        servedTheme = theme
        // Pass CSS as data in WebKit's isolated client world. Check the current document in
        // that world as well because another navigation can begin while WebKit schedules it.
        webView.callAsyncJavaScript(
            "if (location.href === url) document.head.querySelector('style[data-vapor-theme]')?.replaceChildren(css); return null",
            arguments: ["url": documentURL.absoluteString, "css": theme.stylesheet],
            in: nil, in: .defaultClient, completionHandler: nil)
    }

    public func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        VaporPluginNavigation.permits(document: documentURL, target: action.request.url, method: action.request.httpMethod,
                                      mainFrame: action.targetFrame?.isMainFrame == true) ? .allow : .cancel
    }

    public func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        VaporPluginNavigation.permits(document: documentURL, target: response.response.url, method: "GET",
                                      mainFrame: response.isForMainFrame) ? .allow : .cancel
    }

    public func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }

    /// What a page asking for the camera or the microphone gets: always no, without asking the
    /// person. The app's web views never capture; audio is captured only by the speech service.
    public static let mediaCaptureDecision: WKPermissionDecision = .deny

    public func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
                        initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision {
        Self.mediaCaptureDecision
    }

    public func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let request = urlSchemeTask.request
        guard let url = request.url, let rawBody = document?.html, let theme,
              VaporPluginNavigation.permits(document: documentURL, target: url, method: request.httpMethod, mainFrame: true) else {
            urlSchemeTask.didFailWithError(URLError(.unsupportedURL))
            return
        }
        servedTheme = theme
        let wrapped = """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="\(Self.strictCSP)">
        <style data-vapor-theme>\(theme.stylesheet)</style>
        <style>
          body { margin: 0; padding: 12px; background: var(--panel); color: var(--ink); font: 12px/1.45 ui-monospace, Menlo, monospace; }
        </style>
        </head>
        <body>\(rawBody)</body>
        </html>
        """
        let data = Data(wrapped.utf8)
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": "text/html; charset=utf-8",
                "Content-Security-Policy": Self.strictCSP,
            ]
        )!
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    public func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {}
}

@MainActor
private func isolatedPluginView(_ handler: VaporPluginSchemeHandler) -> WKWebView {
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    config.preferences.javaScriptCanOpenWindowsAutomatically = false
    config.setURLSchemeHandler(handler, forURLScheme: VaporPluginSchemeHandler.scheme)
    let webView = WKWebView(frame: .zero, configuration: config)
    webView.navigationDelegate = handler
    webView.uiDelegate = handler
    return webView
}

#if os(macOS)
private struct VaporIsolatedPluginWebView: NSViewRepresentable {
    let document: VaporPluginDocument
    let theme: VaporPluginPanelTheme
    func makeCoordinator() -> VaporPluginSchemeHandler { VaporPluginSchemeHandler() }
    func makeNSView(context: Context) -> WKWebView {
        let view = isolatedPluginView(context.coordinator)
        view.setValue(false, forKey: "drawsBackground")
        return view
    }
    func updateNSView(_ view: WKWebView, context: Context) { context.coordinator.load(document, theme: theme, in: view) }
}
#elseif os(iOS)
private struct VaporIsolatedPluginWebView: UIViewRepresentable {
    let document: VaporPluginDocument
    let theme: VaporPluginPanelTheme
    func makeCoordinator() -> VaporPluginSchemeHandler { VaporPluginSchemeHandler() }
    func makeUIView(context: Context) -> WKWebView {
        let view = isolatedPluginView(context.coordinator)
        view.isOpaque = false
        view.backgroundColor = .clear
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) { context.coordinator.load(document, theme: theme, in: view) }
}
#endif

/// The resolved projections for one workspace and account. Keys include host identity
/// because different hosts may use the same task ID.
public struct VaporSessionSlotProjection: Equatable, Sendable {
    // The daemon returns task IDs. Keep the binding that requested each row
    // so a reattached wrapper cannot inherit its predecessor's controls.
    fileprivate struct Source: Equatable, Sendable {
        let session: Data?
        let account: Data?
        let provider: ProviderKind
        let pid: UInt32?
        let created: UInt64
        let project: Data
        let native: SessionIdentity.Native

        init(_ task: VaporTask) {
            session = task.sessionId.map { Data($0.utf8) }
            account = task.accountId.map { Data($0.utf8) }
            provider = task.provider
            pid = task.pid
            created = task.createdAtSecs
            project = Data(task.project.utf8)
            native = SessionIdentity.Native(task)
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            if case let .unknown(name) = lhs.provider, !name.utf8.elementsEqual(rhs.provider.rawValue.utf8) {
                return false
            }
            return lhs.provider == rhs.provider && lhs.pid == rhs.pid && lhs.created == rhs.created
                && lhs.session == rhs.session && lhs.account == rhs.account
                && lhs.project == rhs.project && lhs.native == rhs.native
        }
    }

    private struct Row: Equatable, Sendable {
        let source: Source
        let slots: [VaporSlotId: VaporViewNode]
        var live: Controls?
    }
    private var sessions: [String: Row] = [:]
    private var composer: [VaporSlotId: VaporViewNode] = [:]
    private var draft: Controls?

    // A reply is an immutable snapshot. The window observes a control at
    // the point of use, so a new badge doesn't re-layout the scroll view,
    // the composer, or even the leading visual in the same card.
    @MainActor
    fileprivate final class Controls: Equatable {
        @MainActor @Observable
        final class Field {
            var node: VaporViewNode = .defaultSlot
            @ObservationIgnored var revision: UInt64 = 0
        }
        private var fields: [VaporSlotId: Field] = [:]

        nonisolated static func == (lhs: Controls, rhs: Controls) -> Bool { lhs === rhs }

        func node(_ key: VaporSlotId) -> VaporViewNode {
            // Reading a default subscribes to its first replacement too.
            // Adding a different slot must not invalidate the dictionary.
            if let field = fields[key] { return field.node }
            let field = Field()
            fields[key] = field
            return field.node
        }

        func revision(_ key: VaporSlotId) -> UInt64 { fields[key]?.revision ?? 0 }

        func update(_ slots: [VaporSlotId: VaporViewNode]) {
            for (key, field) in fields {
                let next = slots[key] ?? .defaultSlot
                if field.node != next {
                    field.revision &+= 1
                    field.node = next
                }
            }
            for (key, node) in slots where node != .defaultSlot && fields[key] == nil {
                let field = Field()
                field.node = node
                fields[key] = field
            }
        }
    }

    @MainActor
    fileprivate func binding(_ sources: [String: Source], reset: Bool) -> Self {
        var next = self
        if reset || next.draft == nil {
            next.draft?.update([:])
            next.draft = Controls()
        }
        for (key, row) in sessions where reset || row.source != sources[key] {
            row.live?.update([:])
            next.sessions[key] = nil
        }
        for (key, source) in sources where next.sessions[key] == nil {
            next.sessions[key] = Row(source: source, slots: [:], live: Controls())
        }
        return next
    }

    @MainActor
    fileprivate func update(_ snapshot: Self, from previous: Self) {
        if snapshot.composer != previous.composer { draft?.update(snapshot.composer) }
        for (key, row) in sessions where snapshot.sessions[key] != previous.sessions[key] {
            let reply = snapshot.sessions[key]
            row.live?.update(reply?.source == row.source ? reply?.slots ?? [:] : [:])
        }
    }

    /// A new wrapper or grant replaces the row's controls. A routine
    /// publication only updates fields on the existing object.
    @MainActor
    package func controlIdentity(for task: VaporTask) -> ObjectIdentifier? {
        guard let row = sessions[task.hostIdentity], row.source == Source(task),
              let controls = row.live else { return nil }
        return ObjectIdentifier(controls)
    }

    /// A replacement can restore the same value before the next frame.
    /// Changes to a sibling slot leave this control's action intact.
    @MainActor
    package func actionRevision(_ slot: VaporSlotId, task: VaporTask) -> UInt64 {
        sessions[task.hostIdentity]?.live?.revision(slot) ?? 0
    }

    @MainActor
    public func node(_ slot: VaporSlotId, task: VaporTask?) -> VaporViewNode {
        guard let task else { return draft?.node(slot) ?? composer[slot] ?? .defaultSlot }
        // spec[impl session.grid.activity]
        // Keep default slots in the template, even inside a stack or tile.
        // Only the current record knows whether its native icon needs attention.
        let node: VaporViewNode
        if let row = sessions[task.hostIdentity], row.source == Source(task) {
            node = row.live?.node(slot) ?? row.slots[slot] ?? .defaultSlot
        } else {
            node = .defaultSlot
        }
        return node.sessionVisual(slot, record: task)
    }

    // The same lookup governs initial reads and withdrawals. A second
    // spelling of a key can make an already displayed control ambiguous.
    private static func grouped(_ tasks: [VaporTask], selectedHost hostId: String?) -> [String: [VaporTask]] {
        guard hostId?.isEmpty != true else { return [:] }
        // A single host needs no reconciliation of qualified and local rows.
        // Keep the original array for the ID ambiguity check.
        if let first = tasks.first,
           tasks.allSatisfy({ !$0.id.isEmpty && SessionIdentity.same($0.hostId, first.hostId) }) {
            if let host = first.hostId {
                guard !host.isEmpty, hostId == nil || SessionIdentity.same(host, hostId) else { return [:] }
            }
            return [(first.hostId ?? hostId).map(SessionIdentity.component) ?? "": tasks]
        }
        let selected = hostId.map(SessionIdentity.component)
        let hosts = Set(tasks.compactMap { $0.hostId.map(SessionIdentity.component) })
        let named = hosts.isEmpty ? [] : Set(tasks.compactMap { $0.hostId == nil ? nil : $0.id })
        let eligible = tasks.filter { task in
            guard !task.id.isEmpty else { return false }
            if let host = task.hostId { return !host.isEmpty && (hostId == nil || SessionIdentity.same(host, hostId)) }
            return hosts.isEmpty || (hosts.count == 1 && !named.contains(task.id) && (selected == nil || hosts.first == selected))
        }
        return Dictionary(grouping: eligible) { $0.hostId.map(SessionIdentity.component) ?? selected ?? "" }
    }

    private static func unambiguous(_ records: [VaporTask]) -> [VaporTask] {
        // Swift's JSON dictionaries cannot represent two canonically
        // equivalent IDs in a single response. Leave ambiguous rows bare.
        var seen = Set<String>(), duplicates = Set<String>()
        for row in records where !seen.insert(row.id).inserted { duplicates.insert(row.id) }
        return duplicates.isEmpty ? records : records.filter { !duplicates.contains($0.id) }
    }

    /// An open menu holds a snapshot. Apply the projection's eligibility and binding rules
    /// again when a person chooses an action, including ambiguous JSON keys on a single Mac.
    public static func actionTarget(_ task: VaporTask, in tasks: [VaporTask], selectedHost: String?) -> VaporTask? {
        let key = (task.hostId ?? selectedHost).map(SessionIdentity.component) ?? ""
        guard let records = grouped(tasks, selectedHost: selectedHost)[key],
              let current = unambiguous(records).first(where: { SessionIdentity.same($0.id, task.id) }),
              current.hasSameArchiveBinding(as: task), Source(current) == Source(task) else { return nil }
        return current
    }

    fileprivate static func sources(_ tasks: [VaporTask], selectedHost: String?) -> [String: Source] {
        var current: [String: Source] = [:]
        current.reserveCapacity(tasks.count)
        for records in grouped(tasks, selectedHost: selectedHost).values {
            for task in unambiguous(records) { current[task.hostIdentity] = Source(task) }
        }
        return current
    }

    private static func retain<T>(_ rows: inout [String: T], by source: (T) -> Source,
                                  matching sources: [String: Source]) {
        for (key, row) in rows where sources[key] != source(row) { rows[key] = nil }
    }

    fileprivate mutating func retain(_ sources: [String: Source]) {
        Self.retain(&sessions, by: \.source, matching: sources)
    }

    // A single named Mac can supply the draft's actions without an
    // explicit selection. A mixed list has no such default.
    fileprivate static func draftHost(_ tasks: [VaporTask], selected: String?) -> String? {
        if let selected { return selected }
        guard let host = tasks.first?.hostId, tasks.allSatisfy({ SessionIdentity.same($0.hostId, host) }) else { return nil }
        return host
    }

    /// Never reuse a daemon reply or a composer action across reads.
    /// Device scripts can time out or read the clock. A hit cannot extend
    /// the original evaluation's lifetime, even if other rows keep changing.
    struct Fallback: Sendable {
        static let refreshInterval: Duration = .seconds(15)

        final class Entry: Sendable {
            let digest: SHA256.Digest
            let slots: [VaporSlotId: VaporViewNode]

            fileprivate let source: Source
            let expires: ContinuousClock.Instant

            init(_ digest: SHA256.Digest, task: VaporTask, at time: ContinuousClock.Instant,
                 slots: [VaporSlotId: VaporViewNode]) {
                source = Source(task)
                expires = time + Fallback.refreshInterval
                self.digest = digest
                self.slots = slots
            }
        }

        var runtime: UUID?
        var revision: SessionListRevision?
        var hosts: Set<Data?> = []
        var rows: [String: Entry] = [:]

        fileprivate mutating func retain(_ tasks: [VaporTask], matching sources: [String: Source]) {
            guard !rows.isEmpty else { return }
            guard hosts == Set(tasks.map { $0.hostId.map { Data($0.utf8) } }) else {
                self = Fallback()
                return
            }
            VaporSessionSlotProjection.retain(&rows, by: \.source, matching: sources)
        }
    }

    struct Batch: Sendable {
        var projection = VaporSessionSlotProjection()
        var fallback = Fallback()
        #if DEBUG
        var encodedRows = 0
        #endif
    }

    @concurrent fileprivate static func load(input: SessionSlotLoader.Input, client: VaporClient?,
                                             previous: Fallback) async -> Batch {
        let runtime = client.flatMap { try? VaporAppCoreBridge.deviceRuntime(for: $0.mode) } ?? .shared
        return await batch(input: input, remote: client?.mode.isCloudRelay == true,
                           runtime: runtime, previous: previous) { ids, slots, target in
            // Paired devices evaluate approved offers locally. Only a loopback
            // daemon may project its own device-approved runtime.
            #if os(macOS)
            if let client, client.mode.isLocalLoopback {
                return try? await client.sessionSlots(ids: ids, slots: slots, hostId: target)
            }
            #endif
            return nil
        }
    }

    // spec[impl sync.compat.released-apps+2]
    static func resolve(tasks: [VaporTask], hostId: String?, remote: Bool, runtime: VaporAppCoreBridge,
                        read: @Sendable ([String], [VaporSlotId], String?) async -> [String: [String: JSONValue]]?) async -> Self {
        await batch(tasks: tasks, hostId: hostId, remote: remote, runtime: runtime, previous: Fallback(), read: read).projection
    }

    static func batch(tasks: [VaporTask], hostId: String?, remote: Bool, runtime: VaporAppCoreBridge,
                      previous: Fallback, now: @Sendable () -> ContinuousClock.Instant = { .now },
                      read: @Sendable ([String], [VaporSlotId], String?) async -> [String: [String: JSONValue]]?) async -> Batch {
        await batch(input: SessionSlotLoader.Input(records: tasks, mode: nil, host: hostId),
                    remote: remote, runtime: runtime, previous: previous, now: now, read: read)
    }

    static func batch(input: SessionSlotLoader.Input, remote: Bool, runtime: VaporAppCoreBridge,
                      previous: Fallback, now: @Sendable () -> ContinuousClock.Instant = { .now },
                      read: @Sendable ([String], [VaporSlotId], String?) async -> [String: [String: JSONValue]]?) async -> Batch {
        let tasks = input.records
        let hostId = input.host
        let slots = VaporSlotId.allCases.filter { $0 != .workspacePages }
        var result = Batch()
        let revision = runtime.reusableSlotRuntime
        result.fallback.runtime = revision
        result.fallback.revision = input.revision
        result.fallback.hosts = Set(tasks.map { $0.hostId.map { Data($0.utf8) } })
        let samePool = previous.runtime == revision && previous.hosts == result.fallback.hosts
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard hostId?.isEmpty != true else { return result }
        let draft = draftHost(tasks, selected: hostId)
        let draftKey = draft.map(SessionIdentity.component) ?? ""
        var groups = grouped(tasks, selectedHost: hostId)
        if groups.isEmpty || (!remote && groups[draftKey] == nil) { groups[draftKey] = [] }
        for key in groups.keys.sorted() {
            guard let records = groups[key], !Task.isCancelled else { return result }
            let target = records.first?.hostId ?? draft
            let rows = unambiguous(records)
            for start in stride(from: 0, to: max(1, rows.count), by: 128) {
                let batch = rows[start..<min(start + 128, rows.count)]
                let response = await read(batch.map(\.id), slots, target)
                guard !Task.isCancelled else { return result }
                for task in batch {
                    guard !Task.isCancelled else { return Batch() }
                    var row: [VaporSlotId: VaporViewNode] = [:]
                    if let response, let index = response.index(forKey: task.id),
                       SessionIdentity.same(response[index].key, task.id) {
                        let wire = response[index].value
                        for (name, value) in wire {
                            if let slot = VaporSlotId(rawValue: name), let node = VaporAppCoreBridge.nativeSlot(value, task: task, projecting: slot) {
                                row[slot] = node
                            }
                        }
                    } else {
                        // The plugin sees this record as JSON. Retain a local
                        // fingerprint, never another copy of its prompt.
                        let key = task.hostIdentity
                        let time = now()
                        // An adjacent reducer edit proves which other rows
                        // still have the same bytes. A skipped edit or full
                        // snapshot needs the fingerprint check below.
                        if samePool, revision != nil, input.unchanged(key, since: previous.revision),
                           let cached = previous.rows[key], time < cached.expires,
                           cached.source == Source(task) {
                            result.fallback.rows[key] = cached
                            if !cached.slots.isEmpty {
                                result.projection.sessions[key] = Row(source: cached.source, slots: cached.slots)
                            }
                            continue
                        }
                        #if DEBUG
                        result.encodedRows += 1
                        #endif
                        let input = VaporAppCoreBridge.SessionSlotInput(task, using: encoder)
                        let digest = revision.flatMap { _ in input.bytes.map { SHA256.hash(data: $0) } }
                        if let digest, samePool, let cached = previous.rows[key],
                           time < cached.expires, cached.digest == digest {
                            result.fallback.rows[key] = cached
                            row = cached.slots
                        } else {
                            guard let evaluated = runtime.evaluateTaskSlots(slots, input: input) else { return Batch() }
                            row = evaluated
                            if let digest { result.fallback.rows[key] = Fallback.Entry(digest, task: task, at: time, slots: row) }
                        }
                    }
                    if !row.isEmpty { result.projection.sessions[task.hostIdentity] = Row(source: Source(task), slots: row) }
                }
                guard !Task.isCancelled else { return Batch() }
                if start == 0, key == draftKey {
                    let composer: [VaporSlotId] = [.composerChips, .composerTools, .composerTextTransforms]
                    result.projection.composer = composer.reduce(into: [:]) { row, slot in
                        let wire = response?[""]?[slot.rawValue]
                        row[slot] = wire.flatMap { VaporAppCoreBridge.nativeSlot($0, task: nil) }
                            ?? runtime.evaluateSlot(VaporSlotContext(slot: slot))
                    }
                }
            }
        }
        return result
    }
}

private struct SessionProjectionKey: EnvironmentKey {
    static let defaultValue = VaporSessionSlotProjection()
}
public extension EnvironmentValues {
    var vaporSessionSlotProjection: VaporSessionSlotProjection {
        get { self[SessionProjectionKey.self] }
        set { self[SessionProjectionKey.self] = newValue }
    }
}

struct SessionSlotLoader: ViewModifier {
    struct Input: Equatable, Sendable {
        let records: [VaporTask]
        let mode: RelayConnectionMode?
        let host: String?
        fileprivate let revision: SessionListRevision?
        fileprivate let replacement: (base: SessionListRevision, key: String,
                                      source: VaporSessionSlotProjection.Source, working: Bool, included: Bool)?

        init(records: [VaporTask], mode: RelayConnectionMode?, host: String?) {
            self.records = records
            self.mode = mode
            self.host = host
            revision = nil
            replacement = nil
        }

        init(pool: PoolState, mode: RelayConnectionMode?) {
            records = pool.filteredTasks
            self.mode = mode
            let selected = pool.selectedHostId
            host = selected
            revision = pool.sessionListRevision
            replacement = pool.sessionReplacement.map {
                ($0.base, $0.row.hostIdentity, VaporSessionSlotProjection.Source($0.row),
                 $0.row.state == .working && !$0.row.needsYou,
                 selected == nil || SessionIdentity.same($0.row.hostId, selected))
            }
        }

        fileprivate func unchanged(_ key: String, since previous: SessionListRevision?) -> Bool {
            guard let previous else { return false }
            if revision == previous { return true }
            guard let replacement else { return false }
            return replacement.base == previous && replacement.key != key
        }

        private func changed(since older: Self) -> Bool? {
            guard let replacement, replacement.base == older.revision else { return nil }
            return replacement.included
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            guard lhs.mode == rhs.mode, SessionIdentity.same(lhs.host, rhs.host),
                  lhs.records.count == rhs.records.count else { return false }
            // A host filter can produce two arrays from the same list.
            if let revision = lhs.revision, revision == rhs.revision { return true }
            let unchanged = lhs.records.withUnsafeBufferPointer { a in
                rhs.records.withUnsafeBufferPointer { b in a.baseAddress == b.baseAddress }
            }
            if unchanged { return true }
            // spec[impl session.grid.scale]
            // The reducer drops identical replacements. The one changed row
            // kept its host, so either both inputs include it or neither does.
            if let changed = lhs.changed(since: rhs) ?? rhs.changed(since: lhs) {
                return !changed
            }
            // Reject ordinary changes before checking exact spellings on
            // every earlier row. This also bounds work for offscreen edits.
            guard lhs.records == rhs.records else { return false }
            return lhs.records.elementsEqual(rhs.records) { a, b in a.sameSurfaceRecord(as: b) }
        }
    }

    struct Request: Equatable {
        let input: Input
        let grants: Int
        let draftHost: String?
        fileprivate let sources: [String: VaporSessionSlotProjection.Source]

        init(input: Input, grants: Int) {
            self.input = input
            self.grants = grants
            draftHost = VaporSessionSlotProjection.draftHost(input.records, selected: input.host)
            sources = VaporSessionSlotProjection.sources(input.records, selectedHost: input.host)
        }

        fileprivate init(input: Input, grants: Int, draftHost: String?, sources: [String: VaporSessionSlotProjection.Source]) {
            self.input = input
            self.grants = grants
            self.draftHost = draftHost
            self.sources = sources
        }

        static func == (lhs: Request, rhs: Request) -> Bool {
            lhs.grants == rhs.grants && lhs.input == rhs.input
        }
    }

    /// A ticket change or a warm lens result does not change the controls.
    /// Observe only their projection, including withdrawals during a read.
    @MainActor @Observable
    final class Publication {
        private var value = VaporSessionSlotProjection()
        private var display = VaporSessionSlotProjection()
        private var grantsRevision = 0
        @ObservationIgnored private var bindings: [String: VaporSessionSlotProjection.Source] = [:]
        @ObservationIgnored private var ticket: UUID?
        @ObservationIgnored private var mode: RelayConnectionMode?
        @ObservationIgnored private var host: String?
        @ObservationIgnored private var draftHost: String?
        @ObservationIgnored private var grants: Int?

        @ObservationIgnored private var fallback = VaporSessionSlotProjection.Fallback()
        @ObservationIgnored private var boundRevision: SessionListRevision?
        @ObservationIgnored private var nextHostRead: ContinuousClock.Instant?
        #if DEBUG
        @ObservationIgnored private(set) var filterPasses = 0
        #endif

        func currentRequest(_ input: Input) -> Request {
            request(input, grants: grantsRevision)
        }

        // A retained action can run before SwiftUI starts the replacement task.
        // Revoke its controls and the ticket for the previous read together.
        func grantsChanged(for input: Input?) {
            guard let input else { return }
            grantsRevision &+= 1
            _ = begin(currentRequest(input))
        }

        func request(_ input: Input, grants: Int) -> Request {
            guard let boundRevision, SessionIdentity.same(host, input.host) else {
                return Request(input: input, grants: grants)
            }
            // A single accepted replacement preserves every exact host and
            // task ID. Membership, duplicates, and the draft host can't move.
            if input.revision == boundRevision {
                return Request(input: input, grants: grants, draftHost: draftHost, sources: bindings)
            }
            guard let replacement = input.replacement, replacement.base == boundRevision else {
                return Request(input: input, grants: grants)
            }
            var next = bindings
            if let old = next[replacement.key], old != replacement.source {
                next[replacement.key] = replacement.source
            }
            return Request(input: input, grants: grants, draftHost: draftHost, sources: next)
        }

        private func matches(_ request: Request) -> Bool {
            mode == request.input.mode && grants == request.grants
                && SessionIdentity.same(host, request.input.host)
                && SessionIdentity.same(draftHost, request.draftHost)
        }

        private func eligible(_ projection: VaporSessionSlotProjection, for request: Request) -> VaporSessionSlotProjection {
            guard matches(request) else { return .init() }
            var current = projection
            #if DEBUG
            filterPasses += 1
            #endif
            current.retain(request.sources)
            return current
        }

        // Read the observed property before checking the scope. The first
        // reply or a new binding must wake views that saw an empty result.
        func visible(_ request: Request) -> VaporSessionSlotProjection {
            eligible(value, for: request)
        }

        func presented(_ request: Request) -> VaporSessionSlotProjection {
            // spec[impl session.grid.scale]
            // Read the observed display even on a miss. Its live controls are
            // bound to these sources in begin, before a host reply can arrive.
            let current = display
            if matches(request), bindings == request.sources { return current }
            return eligible(current, for: request)
        }

        // Reuse unaffected rows, but discard withdrawn bindings before a
        // replacement read. A switch away and back needs a new reply.
        func begin(_ request: Request) -> UUID {
            let sameScope = matches(request)
            let rebound = !sameScope || bindings != request.sources
            // Throttle only a known working row. Changes to grants, host,
            // session identity, and requests for attention bypass the wait.
            let edit = request.input.replacement
            if rebound || edit?.base != boundRevision || edit?.working != true {
                nextHostRead = nil
            }
            if rebound {
                let retained = visible(request)
                display = display.binding(request.sources, reset: !sameScope)
                bindings = request.sources
                if retained != value { value = retained }
            }
            // Another update may supersede this read before it can publish.
            // Keep eligible rows from the last completed read across that gap.
            // A single accepted edit keeps every host, including hosts with
            // ambiguous rows that do not appear in the source dictionary.
            let sameMembers = boundRevision != nil
                && (edit?.base == boundRevision || request.input.revision == boundRevision)
            if !sameScope {
                fallback = VaporSessionSlotProjection.Fallback()
            } else if rebound || !sameMembers {
                #if DEBUG
                filterPasses += 1
                #endif
                fallback.retain(request.input.records, matching: request.sources)
            }
            mode = request.input.mode
            host = request.input.host
            draftHost = request.draftHost
            boundRevision = request.input.revision
            grants = request.grants
            let next = UUID()
            ticket = next
            return next
        }

        func start(_ request: Request) -> (ticket: UUID, previous: VaporSessionSlotProjection.Fallback) {
            let ticket = begin(request)
            return (ticket, fallback)
        }

        func startCurrent(_ request: Request) -> (ticket: UUID, previous: VaporSessionSlotProjection.Fallback)? {
            guard request.grants == grantsRevision else { return nil }
            return start(request)
        }

        func admitHostRead(_ id: UUID, now: () -> ContinuousClock.Instant = { .now },
                           sleepUntil: (ContinuousClock.Instant) async throws -> Void = {
                               try await ContinuousClock().sleep(until: $0)
                           }) async -> Bool {
            guard ticket == id, !Task.isCancelled else { return false }
            if let nextHostRead, now() < nextHostRead {
                do { try await sleepUntil(nextHostRead) } catch { return false }
            }
            guard ticket == id, !Task.isCancelled else { return false }
            // Only an admitted read moves the deadline. A stream of
            // headlines cannot keep deferring the next host request.
            nextHostRead = now().advanced(by: .milliseconds(100))
            return true
        }

        func publish(_ result: VaporSessionSlotProjection, ticket: UUID,
                     fallback: VaporSessionSlotProjection.Fallback = VaporSessionSlotProjection.Fallback()) {
            guard ticket == self.ticket else { return }
            self.fallback = fallback
            if result != value {
                display.update(result, from: value)
                value = result
            }
        }
    }

    static func grantChanges(for mode: RelayConnectionMode?, notifications: NotificationCenter = .default)
        -> some Publisher<Void, Never> {
        notifications.publisher(for: .vaporDeviceExtensionsChanged).map { _ in () }
            .merge(with: HostExtensionInstall.changes(for: mode))
    }

    let client: VaporClient?
    let input: Input?

    init(client: VaporClient?, hostId: String?, visible: Bool, tasks: () -> [VaporTask]) {
        // The menu and window keep their hosting views when closed. A nil
        // client alone requests local lens evaluation for offline previews.
        let active = visible || client == nil
        self.client = active ? client : nil
        input = active ? Input(records: tasks(), mode: client?.mode, host: hostId) : nil
    }

    init(client: VaporClient?, visible: Bool, pool: () -> PoolState) {
        let active = visible || client == nil
        self.client = active ? client : nil
        input = active ? Input(pool: pool(), mode: client?.mode) : nil
    }

    @State private var publication = Publication()
    func body(content: Content) -> some View {
        let request = input.map(publication.currentRequest)
        content
            .environment(\.vaporSessionSlotProjection, request.map(publication.presented) ?? .init())
            .onReceive(Self.grantChanges(for: client?.mode)) { publication.grantsChanged(for: input) }
            .task(id: request) {
                guard !Task.isCancelled else { return }
                guard let request else {
                    publication = Publication()
                    return
                }
                let input = request.input
                guard var read = publication.startCurrent(request) else { return }
                repeat {
                    #if os(macOS)
                    if client?.mode.isLocalLoopback == true {
                        guard await publication.admitHostRead(read.ticket) else { return }
                    }
                    #endif
                    let value = await VaporSessionSlotProjection.load(input: input, client: client,
                                                                     previous: read.previous)
                    guard !Task.isCancelled else { return }
                    publication.publish(value.projection, ticket: read.ticket, fallback: value.fallback)
                    // The periodic read rechecks every device lens as well.
                    read.previous = VaporSessionSlotProjection.Fallback()
                    #if os(macOS)
                    guard client?.mode.isLocalLoopback == true else { return }
                    do { try await Task.sleep(for: VaporSessionSlotProjection.Fallback.refreshInterval) } catch { return }
                    #else
                    break
                    #endif
                } while !Task.isCancelled
            }
    }
}

extension View {
    package func vaporSessionSlots(pool: @autoclosure () -> PoolState, client: VaporClient?, visible: Bool) -> some View {
        modifier(SessionSlotLoader(client: client, visible: visible, pool: pool))
    }
}

public extension View {
    func vaporSessionSlots(tasks: @autoclosure () -> [VaporTask], client: VaporClient?,
                           hostId: String? = nil, visible: Bool = true) -> some View {
        modifier(SessionSlotLoader(client: client, hostId: hostId, visible: visible, tasks: tasks))
    }
}

public struct VaporSessionSlot<Content: View>: View {
    @Environment(\.vaporSessionSlotProjection) private var projection
    let slot: VaporSlotId
    let task: VaporTask?
    let providerSlot: Int
    let action: (@MainActor (String) -> Void)?
    var detailActions: SessionDetailActions?
    let content: () -> Content

    public init(_ slot: VaporSlotId, task: VaporTask? = nil, providerSlot: Int = 1,
                onAction: (@MainActor (String) -> Void)? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.slot = slot
        self.task = task
        self.providerSlot = providerSlot
        self.action = onAction
        self.content = content
        detailActions = SessionDetailActions(slot: slot, task: task, hasHandler: onAction != nil)
    }

    // spec[impl plugin.region.compose-data]
    // A tap can arrive after a card moves, or even after it moves back.
    // Keep the original slot's revision with the action its button rendered.
    func renderer(in projection: VaporSessionSlotProjection) -> VaporSlotRenderer<Content> {
        let node = projection.node(slot, task: task)
        var handler = action
        if let task, let action, detailActions != nil {
            let revision = projection.actionRevision(slot, task: task)
            handler = { [slot] id in
                guard node != .defaultSlot, projection.actionRevision(slot, task: task) == revision,
                      projection.node(slot, task: task) == node else { return }
                action(id)
            }
        }
        var renderer = VaporSlotRenderer(node: node, fallbackSeed: task?.id, providerSlot: providerSlot,
                                         onAction: handler, defaultContent: content)
        renderer.detailActions = detailActions
        return renderer
    }

    public var body: some View {
        renderer(in: projection)
            .transformEnvironment(\.vaporBlobSource) { source in
                if let client = source?.client, let host = task?.hostId {
                    source = VaporBlobSource(client: client, hostId: host)
                }
            }
    }
}

public extension VaporSessionSlot where Content == EmptyView {
    init(_ slot: VaporSlotId, task: VaporTask? = nil, providerSlot: Int = 1,
         onAction: (@MainActor (String) -> Void)? = nil) {
        self.init(slot, task: task, providerSlot: providerSlot, onAction: onAction) { EmptyView() }
    }
}
