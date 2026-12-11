// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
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
    private struct ImageRequest: Hashable { let hash: String; let mode: RelayConnectionMode?; let host: String? }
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
                        Text(fallbackGlyph ?? VaporGlyph.sparkle.rawValue)
                            .font(VaporFont.hostRegular(sizePt * 0.72))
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

    public var body: some View {
        switch node {
        case .defaultSlot:
            defaultContent()

        case .sessionAvatar(let id, let size, let status):
            ZStack(alignment: .bottomTrailing) {
                VaporEntityAvatar(.session, id: id, size: CGFloat(size))
                Circle().fill(VaporTaskMarkView.dotColor(for: status))
                    .frame(width: size * 0.34, height: size * 0.34)
                    .overlay(Circle().strokeBorder(VaporTheme.panelBg, lineWidth: 1.25))
                    .offset(x: 1.5, y: 1.5)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(VaporTaskMarkView.spokenState(status))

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
                    VaporSlotRenderer(node: child, fallbackSeed: fallbackSeed, providerSlot: providerSlot,
                                      onAction: onAction, defaultContent: defaultContent)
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
                        VaporSlotRenderer(
                            node: child,
                            fallbackSeed: fallbackSeed,
                            providerSlot: providerSlot,
                            onAction: onAction,
                            defaultContent: defaultContent
                        )
                    }
                }
            case .vertical:
                VStack(alignment: .leading, spacing: CGFloat(spacingPt)) {
                    ForEach(Array(children.enumerated()), id: \.offset) { _, child in
                        VaporSlotRenderer(
                            node: child,
                            fallbackSeed: fallbackSeed,
                            providerSlot: providerSlot,
                            onAction: onAction,
                            defaultContent: defaultContent
                        )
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
                            VaporSlotRenderer(
                                node: row,
                                fallbackSeed: fallbackSeed,
                                providerSlot: providerSlot,
                                onAction: onAction,
                                defaultContent: defaultContent
                            )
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
                onAction: onAction
            )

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
                            Text(row.value)
                                .font(VaporFont.regular(11.5))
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
                    Text(title)
                        .font(VaporFont.bold(12))
                        .foregroundStyle(tone == .neutral ? VaporTheme.ink : tint)
                }
                Text(message)
                    .font(VaporFont.regular(11.5))
                    .foregroundStyle(VaporTheme.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)

                if let actionLabel, let actionId {
                    Button(actionLabel) {
                        onAction?(actionId)
                    }
                    .buttonStyle(VaporActionButtonStyle(variant: tone == .warn ? .inverted : .secondary, compact: true))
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
            Button(label) {
                onAction?(id)
            }
            .buttonStyle(VaporActionButtonStyle(variant: styleVariant, compact: true))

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

    var body: some View {
        let unansweredCount = questions.filter(\.isUnansweredOwnerQuestion).count
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {

                Text(thread.title)
                    .font(VaporFont.bold(12.5))
                    .foregroundStyle(VaporTheme.ink)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)

                VaporMonoChip(text: thread.status)
            }

            HStack(spacing: 6) {
                Text(thread.project)
                    .font(VaporFont.regular(11))
                    .foregroundStyle(VaporTheme.accent)
                Text("· \(thread.authorLabel)")
                    .font(VaporFont.regular(11))
                    .foregroundStyle(VaporTheme.inkMuted)
                if !posts.isEmpty {
                    Text("· \(posts.count) post\(posts.count == 1 ? "" : "s")")
                        .font(VaporFont.regular(11))
                        .foregroundStyle(VaporTheme.inkSubtle)
                }
                if unansweredCount > 0 {
                    VaporMonoChip(text: "\(unansweredCount) needs you", tint: VaporTheme.warn)
                }
            }

            if let latest = posts.last {
                Text(latest.bodyMd)
                    .font(VaporFont.reading(11.5))
                    .foregroundStyle(VaporTheme.ink.opacity(0.88))
                    .lineSpacing(2)
                    .lineLimit(decisions.isEmpty ? 3 : nil)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !decisions.isEmpty {
                VaporHairline(subtle: true)
                ForEach(decisions.prefix(3)) { dec in
                    HStack(spacing: 6) {
                        VaporGlyphIcon(glyph: .check, size: 11).foregroundStyle(VaporTheme.ok)
                        Text("\(dec.title) — \(dec.rationale)")
                            .font(VaporFont.regular(11))
                            .foregroundStyle(VaporTheme.inkMuted)
                            .lineLimit(2)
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
        .onTapGesture {
            onAction?("forum.thread.\(thread.id)")
        }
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
    fileprivate var sessions: [String: [VaporSlotId: VaporViewNode]] = [:]

    public func node(_ slot: VaporSlotId, task: VaporTask?) -> VaporViewNode {
        if let projected = sessions[task?.hostIdentity ?? ""]?[slot] { return projected }
        return task.map { VaporViewNode.defaultSlot.sessionVisual(slot, record: $0) } ?? .defaultSlot
    }

    @concurrent fileprivate static func load(tasks: [VaporTask], client: VaporClient?, hostId: String?) async -> Self {
        let slots = VaporSlotId.allCases.filter { $0 != .workspacePages }
        var result = Self()
        let runtime = client.flatMap { try? VaporAppCoreBridge.deviceRuntime(for: $0.mode) } ?? .shared
        let remote = client?.mode.isCloudRelay == true
        var groups = Dictionary(grouping: tasks, by: { remote ? ($0.hostId ?? hostId ?? "") : (hostId ?? "") })
        if groups.isEmpty { groups[hostId ?? ""] = [] }
        for host in groups.keys.sorted() {
            guard let records = groups[host], !Task.isCancelled else { return result }
            for start in stride(from: 0, to: max(1, records.count), by: 128) {
                let batch = records[start..<min(start + 128, records.count)]
                let target = host.isEmpty ? nil : host
                let response: [String: [String: JSONValue]]?
                // Only a loopback daemon may project its own device-approved runtime. A phone or
                // another Mac evaluates synchronized offers locally after its own review.
                #if os(macOS)
                if let client, client.mode.isLocalLoopback {
                    response = try? await client.sessionSlots(ids: batch.map(\.id), slots: slots, hostId: target)
                } else { response = nil }
                #else
                response = nil
                #endif
                guard !Task.isCancelled else { return result }
                for task in batch {
                    var row: [VaporSlotId: VaporViewNode] = [:]
                    if let wire = response?[task.id] {
                        for (name, value) in wire {
                            if let slot = VaporSlotId(rawValue: name), let node = VaporAppCoreBridge.nativeSlot(value, task: task) {
                                row[slot] = node.sessionVisual(slot, record: task)
                            }
                        }
                    } else {
                        for slot in slots {
                            let node = runtime.evaluateTaskSlot(slot, task: task)
                            if node != .defaultSlot { row[slot] = node.sessionVisual(slot, record: task) }
                        }
                    }
                    result.sessions[task.hostIdentity] = row
                }
                if start == 0, !remote || target == hostId || (hostId == nil && groups.count == 1) {
                    result.sessions[""] = [VaporSlotId.composerChips, .composerTools, .composerTextTransforms].reduce(into: [:]) { row, slot in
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

private struct SessionSlotLoader: ViewModifier {
    struct Input: Equatable {
        let records: [VaporTask]
        let mode: RelayConnectionMode?
        let host: String?
    }
    let client: VaporClient?
    let input: Input
    @State private var projection = VaporSessionSlotProjection()
    @State private var loaded: Input?
    @State private var grantsRevision = 0
    private struct Request: Equatable { let input: Input; let grants: Int }
    func body(content: Content) -> some View {
        content
            .environment(\.vaporSessionSlotProjection, loaded?.mode == input.mode && loaded?.host == input.host ? projection : .init())
            .onReceive(NotificationCenter.default.publisher(for: .vaporDeviceExtensionsChanged)) { _ in grantsRevision &+= 1 }
            .task(id: Request(input: input, grants: grantsRevision)) {
                repeat {
                    let value = await VaporSessionSlotProjection.load(tasks: input.records, client: client, hostId: input.host)
                    guard !Task.isCancelled else { return }
                    if value != projection { projection = value }
                    loaded = input
                    #if os(macOS)
                    guard client?.mode.isLocalLoopback == true else { return }
                    do { try await Task.sleep(for: .seconds(15)) } catch { return }
                    #else
                    break
                    #endif
                } while !Task.isCancelled
            }
    }
}

public extension View {
    func vaporSessionSlots(tasks: [VaporTask], client: VaporClient?, hostId: String? = nil) -> some View {
        modifier(SessionSlotLoader(client: client, input: .init(records: tasks, mode: client?.mode, host: hostId)))
    }
}

public struct VaporSessionSlot<Content: View>: View {
    @Environment(\.vaporSessionSlotProjection) private var projection
    let slot: VaporSlotId
    let task: VaporTask?
    let providerSlot: Int
    let action: (@MainActor (String) -> Void)?
    let content: () -> Content

    public init(_ slot: VaporSlotId, task: VaporTask? = nil, providerSlot: Int = 1,
                onAction: (@MainActor (String) -> Void)? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.slot = slot
        self.task = task
        self.providerSlot = providerSlot
        self.action = onAction
        self.content = content
    }

    public var body: some View {
        VaporSlotRenderer(node: projection.node(slot, task: task), fallbackSeed: task?.id,
                          providerSlot: providerSlot, onAction: action, defaultContent: content)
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
