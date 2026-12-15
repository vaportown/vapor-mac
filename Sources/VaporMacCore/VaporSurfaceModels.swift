// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import Foundation

// MARK: - Canonical Arbitrary JSON Value (100% Foundation-only, Linux + macOS + iOS)

/// Forward-compatible, Sendable JSON value used by open entity `facets` bags and declarative plugin slots.
public enum JSONValue: Codable, Equatable, Hashable, Sendable {
    case double(Double)
    case bool(Bool)
    case string(String)
    case object([String: JSONValue])
    case array([JSONValue])
    case int(Int64)
    case null

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int64.self) {
            self = .int(i)
        } else if let d = try? container.decode(Double.self) {
            self = .double(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([JSONValue].self) {
            self = .array(arr)
        } else if let obj = try? container.decode([String: JSONValue].self) {
            self = .object(obj)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSONValue payload"
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let b):
            try container.encode(b)
        case .int(let i):
            try container.encode(i)
        case .double(let d):
            try container.encode(d)
        case .string(let s):
            try container.encode(s)
        case .array(let arr):
            try container.encode(arr)
        case .object(let obj):
            try container.encode(obj)
        }
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var intValue: Int64? {
        switch self {
        case .int(let i): return i
        case .double(let d): return Int64(exactly: d)
        default: return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let d): return d
        case .int(let i): return Double(i)
        default: return nil
        }
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let obj) = self { return obj }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let arr) = self { return arr }
        return nil
    }

    public subscript(key: String) -> JSONValue? {
        guard case .object(let obj) = self else { return nil }
        return obj[key]
    }
}

extension JSONValue: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
}

extension JSONValue: ExpressibleByBooleanLiteral {
    public init(booleanLiteral value: Bool) { self = .bool(value) }
}

extension JSONValue: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: Int64) { self = .int(value) }
}

extension JSONValue: ExpressibleByFloatLiteral {
    public init(floatLiteral value: Double) { self = .double(value) }
}

extension JSONValue: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
}

extension JSONValue: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        var dict: [String: JSONValue] = [:]
        for (k, v) in elements { dict[k] = v }
        self = .object(dict)
    }
}

// MARK: - Cross-Surface Viewport & Slot Contracts

/// Canonical cross-surface layout class (`Compact == Narrow Mac < 620pt == iOS`, `Regular >= 620pt`).
public enum VaporViewportClass: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case compact
    case regular

    /// Breakpoint below which macOS main window collapses seamlessly into the iOS single-column stack.
    public static let compactBreakpointPoints = Double(VaporSurfaceTokens.regularMinPoints)
    /// Terminal column threshold matching `vapor-tui` (`< 100 cols` -> compact).
    public static let compactBreakpointColumns = VaporSurfaceTokens.regularMinColumns

    public static func resolve(widthPoints: Double) -> VaporViewportClass {
        widthPoints < compactBreakpointPoints ? .compact : .regular
    }

    public static func resolve(terminalColumns: Int) -> VaporViewportClass {
        terminalColumns < compactBreakpointColumns ? .compact : .regular
    }
}

/// Emacs `defadvice`-style composition combinator for malleable UI slots.
public enum VaporSlotAdviceKind: String, Codable, Equatable, Hashable, Sendable {
    case around
    case after
    case replace
}

public enum VaporBadgeTone: String, Codable, Equatable, Hashable, Sendable {
    case rexBlue = "rex_blue"
    case accent
    case neutral
    case err
    case ok
    case warn
}

public enum VaporStackAxis: String, Codable, Equatable, Hashable, Sendable {
    case horizontal
    case vertical
}

public struct VaporKeyValueRow: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let label: String
    public let value: String
    public let monospace: Bool

    public init(id: String? = nil, label: String, value: String, monospace: Bool = true) {
        self.id = id ?? label
        self.label = label
        self.value = value
        self.monospace = monospace
    }
}

public struct VaporViewSection: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let title: String
    public let dotTone: VaporBadgeTone?
    public let rows: [VaporViewNode]

    public init(id: String, title: String, dotTone: VaporBadgeTone? = nil, rows: [VaporViewNode]) {
        self.id = id
        self.title = title
        self.dotTone = dotTone
        self.rows = rows
    }
}

/// Deterministic 2D vector drawing commands rendered natively via `SwiftUI.Canvas`.
public enum VaporCanvasCommand: Codable, Equatable, Hashable, Sendable {
    case clear(hexColor: String)
    case line(x1: Double, y1: Double, x2: Double, y2: Double, strokeHex: String, lineWidth: Double)
    case circle(cx: Double, cy: Double, radius: Double, fillHex: String?, strokeHex: String?, lineWidth: Double)
    case roundedRect(x: Double, y: Double, width: Double, height: Double, radius: Double, fillHex: String?, strokeHex: String?)
    case cubicCurve(x0: Double, y0: Double, cx1: Double, cy1: Double, cx2: Double, cy2: Double, x1: Double, y1: Double, strokeHex: String, lineWidth: Double)
}

/// A plugin origin and its document path are computed from the actual UTF-8 bytes.
public struct VaporPluginDocument: Equatable, Sendable {
    public let id: String
    public let html: String

    public init(id: String, html: String) { self.id = id; self.html = html }

    public static func == (left: Self, right: Self) -> Bool {
        left.id.utf8.elementsEqual(right.id.utf8) && left.html.utf8.elementsEqual(right.html.utf8)
    }
}

extension VaporSlotId {
    var drawsSessionAvatar: Bool { self == .sessionRowLeadingVisual || self == .sessionDetailHeaderVisual }
}

/// Declarative Tier-1 / Tier-3 UI node tree produced by `vapor-app-core` slot presenters and plugins.
public indirect enum VaporViewNode: Codable, Equatable, Hashable, Sendable {
    /// Renders the host surface's native built-in view for this slot (used inside `:around` lenses).
    case defaultSlot
    case sessionAvatar(id: String, size: Double, status: TaskMark)
    /// A plugin-provided content-addressed image with an optional status badge.
    case iconTile(
        sha256: String,
        sizePt: Double = 18.0,
        cornerRadiusPt: Double = 4.5,
        statusMark: TaskMark? = nil,
        wrapsDefaultSlot: Bool = false,
        fallbackGlyph: String? = nil,
        accentHex: String? = nil,
        child: VaporViewNode? = nil
    )
    case badgePill(text: String, tone: VaporBadgeTone = .neutral, glyph: String? = nil)
    case stack(axis: VaporStackAxis, spacingPt: Double = 6.0, children: [VaporViewNode])
    case sectionList(sections: [VaporViewSection])
    case threadView(
        thread: ForumThread,
        posts: [ForumPost],
        questions: [ForumQuestion] = [],
        decisions: [ForumDecision] = []
    )
    /// Complete Forum prose has its own presentation. The byline and ordinary card values stay literal.
    case forumEntry(title: String, body: String?, byline: String?)
    case keyValueCard(title: String?, rows: [VaporKeyValueRow])
    case statusBanner(
        tone: VaporBadgeTone,
        title: String,
        message: String,
        actionLabel: String? = nil,
        actionId: String? = nil
    )
    case actionButton(id: String, label: String, variant: String = "secondary", glyph: String? = nil)
    case canvas2D(widthPt: Double, heightPt: Double, commands: [VaporCanvasCommand])
    /// Tier-3 isolated `WKWebView` surface served strictly over `vapor-plugin://` with `connect-src 'none'`.
    case isolatedWebSurface(pluginId: String, title: String, html: String, heightPt: Double = 240.0)

    // Swift compares canonically equivalent strings as equal. Isolated documents use
    // their original bytes for origin and path, including inside a stack or section.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        switch lhs {
        case .defaultSlot:
            guard case .defaultSlot = rhs else { return false }
            return true
        case let .sessionAvatar(id, size, status):
            guard case let .sessionAvatar(otherID, otherSize, otherStatus) = rhs else { return false }
            return (id, size, status) == (otherID, otherSize, otherStatus)
        case let .iconTile(hash, size, radius, status, wraps, glyph, tint, child):
            guard case let .iconTile(otherHash, otherSize, otherRadius, otherStatus, otherWraps, otherGlyph, otherTint, otherChild) = rhs else { return false }
            return (hash, size, radius, status) == (otherHash, otherSize, otherRadius, otherStatus) &&
                (wraps, glyph, tint, child) == (otherWraps, otherGlyph, otherTint, otherChild)
        case let .badgePill(text, tone, glyph):
            guard case let .badgePill(otherText, otherTone, otherGlyph) = rhs else { return false }
            return (text, tone, glyph) == (otherText, otherTone, otherGlyph)
        case let .stack(axis, spacing, children):
            guard case let .stack(otherAxis, otherSpacing, otherChildren) = rhs else { return false }
            return (axis, spacing, children) == (otherAxis, otherSpacing, otherChildren)
        case let .sectionList(sections):
            guard case let .sectionList(other) = rhs else { return false }
            return sections == other
        case let .threadView(thread, posts, questions, decisions):
            guard case let .threadView(otherThread, otherPosts, otherQuestions, otherDecisions) = rhs else { return false }
            return (thread, posts, questions, decisions) == (otherThread, otherPosts, otherQuestions, otherDecisions)
        case let .forumEntry(title, body, byline):
            guard case let .forumEntry(otherTitle, otherBody, otherByline) = rhs else { return false }
            return (title, body, byline) == (otherTitle, otherBody, otherByline)
        case let .keyValueCard(title, rows):
            guard case let .keyValueCard(otherTitle, otherRows) = rhs else { return false }
            return (title, rows) == (otherTitle, otherRows)
        case let .statusBanner(tone, title, message, label, id):
            guard case let .statusBanner(otherTone, otherTitle, otherMessage, otherLabel, otherID) = rhs else { return false }
            return (tone, title, message, label, id) == (otherTone, otherTitle, otherMessage, otherLabel, otherID)
        case let .actionButton(id, label, variant, glyph):
            guard case let .actionButton(otherID, otherLabel, otherVariant, otherGlyph) = rhs else { return false }
            return (id, label, variant, glyph) == (otherID, otherLabel, otherVariant, otherGlyph)
        case let .canvas2D(width, height, commands):
            guard case let .canvas2D(otherWidth, otherHeight, otherCommands) = rhs else { return false }
            return (width, height, commands) == (otherWidth, otherHeight, otherCommands)
        case let .isolatedWebSurface(id, title, html, height):
            guard case let .isolatedWebSurface(otherID, otherTitle, otherHTML, otherHeight) = rhs else { return false }
            return title == otherTitle && height == otherHeight &&
                VaporPluginDocument(id: id, html: html) == VaporPluginDocument(id: otherID, html: otherHTML)
        }
    }

    /// Older bundled runtimes return a built-in icon around the native mark. Keep the native
    /// identity tile in that slot even when the older runtime names an image from a past title.
    public func sessionVisual(_ slot: VaporSlotId, record: VaporTask) -> Self {
        guard slot.drawsSessionAvatar else { return self }
        let standardSize: Double = slot == .sessionRowLeadingVisual ? 18 : 20
        let status = TaskPresentation.mark(for: record)
        let avatar = Self.sessionAvatar(id: record.id, size: standardSize, status: status)
        switch self {
        case .defaultSlot: return avatar
        case let .iconTile(sha, size, radius, supplied, wraps, glyph, accent, content):
            // A wire tile around the native slot follows the session. A lens
            // can also supply a fixed status, or deliberately omit its badge.
            let followsSession = wraps && supplied == nil && content == .defaultSlot
            let mark = followsSession ? status : supplied
            let child = followsSession ? nil : content
            // A custom presenter can use the very same stored image and still supply its
            // own shape, status or colors. Match the composition shipped by the old clients.
            if wraps, child == nil, size == standardSize, radius == standardSize / 4, mark == status {
                if let stored = record.sessionArtIconSha256 {
                    let digest = sha.hasPrefix("sha256:") ? String(sha.dropFirst(7)) : sha
                    let original = record.facets["session-art"]
                    let stockFallback = glyph == (original?["fallback_glyph"]?.stringValue ?? "\u{f06a9}") &&
                        accent?.lowercased() == (original?["accent_hex"]?.stringValue ?? "#e85d2a").lowercased()
                    if digest == stored, (glyph == nil && accent == nil) || stockFallback { return avatar }
                } else {
                    #if canImport(CryptoKit)
                    if slot == .sessionRowLeadingVisual, EntityAvatar.matchesSessionPresenter(record: record, glyph: glyph, accent: accent) {
                        return avatar
                    }
                    #endif
                }
            }
            guard followsSession || child != nil else { return self }
            return .iconTile(sha256: sha, sizePt: size, cornerRadiusPt: radius, statusMark: mark, wrapsDefaultSlot: wraps,
                             fallbackGlyph: glyph, accentHex: accent, child: child?.sessionVisual(slot, record: record))
        case let .stack(axis, spacing, children):
            return .stack(axis: axis, spacingPt: spacing, children: children.map { $0.sessionVisual(slot, record: record) })
        case .sectionList(let sections):
            return .sectionList(sections: sections.map { section in
                VaporViewSection(id: section.id, title: section.title, dotTone: section.dotTone,
                                 rows: section.rows.map { $0.sessionVisual(slot, record: record) })
            })
        default: return self
        }
    }

    /// Returns true if this node tree invokes `.defaultSlot` anywhere within its hierarchy.
    public var containsDefaultSlot: Bool {
        switch self {
        case .defaultSlot:
            return true
        case .iconTile(_, _, _, _, let wraps, _, _, let child):
            return wraps || child?.containsDefaultSlot == true
        case .stack(_, _, let children):
            return children.contains(where: \.containsDefaultSlot)
        case .sectionList(let sections):
            return sections.contains { $0.rows.contains(where: \.containsDefaultSlot) }
        case .sessionAvatar, .badgePill, .threadView, .forumEntry, .keyValueCard, .statusBanner, .actionButton, .canvas2D, .isolatedWebSurface:
            return false
        }
    }
}

/// Metadata for a workspace-level plugin page (`workspace.pages`, e.g. `@vapor/forum`).
public struct VaporWorkspacePageDescriptor: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let pluginId: String
    public let title: String
    public let glyph: String
    public let badgeCount: Int
    public let rootNode: VaporViewNode

    public init(
        id: String,
        pluginId: String,
        title: String,
        glyph: String = "comment-discussion",
        badgeCount: Int = 0,
        rootNode: VaporViewNode
    ) {
        self.id = id
        self.pluginId = pluginId
        self.title = title
        self.glyph = glyph
        self.badgeCount = badgeCount
        self.rootNode = rootNode
    }
}
