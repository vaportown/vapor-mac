// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: MIT

import Foundation
#if canImport(VaporCoreBindings)
import VaporCoreBindings
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Owns one Rust app-core handle and all returned strings. The desktop bundle and the
/// iOS framework provide the same C exports as vapor-app-core/include/vapor_app_core.h.
private final class NativeAppCore: @unchecked Sendable {
    typealias New = @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> OpaquePointer?
    typealias Free = @convention(c) (OpaquePointer) -> Void
    typealias StringFree = @convention(c) (UnsafeMutablePointer<CChar>) -> Void
    typealias Slot = @convention(c) (OpaquePointer, UnsafePointer<CChar>, UnsafePointer<CChar>, UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
    typealias Page = @convention(c) (OpaquePointer, UnsafePointer<CChar>, UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?

    typealias Project = @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>, Float) -> UnsafeMutablePointer<CChar>?

    let library: UnsafeMutableRawPointer
    let project: Project
    let handle: OpaquePointer
    let free: Free
    let stringFree: StringFree
    let slot: Slot
    let page: Page
    let lock = NSLock()

    init?(path: String?) {
        let resolved = path ?? Bundle.main.privateFrameworksURL?.appendingPathComponent("VaporAppCore.framework/VaporAppCore").path
        guard let resolved, let lib = dlopen(resolved, RTLD_NOW | RTLD_LOCAL) else { return nil }
        func symbol<T>(_ name: String, _: T.Type) -> T? {
            dlsym(lib, name).map { unsafeBitCast($0, to: T.self) }
        }
        guard let make = symbol("vapor_core_new", New.self),
              let free = symbol("vapor_core_free", Free.self),
              let stringFree = symbol("vapor_core_string_free", StringFree.self),
              let slot = symbol("vapor_core_evaluate_slot_json", Slot.self),
              let page = symbol("vapor_core_evaluate_page_json", Page.self),
              let project = symbol("vapor_core_project_sessions_json", Project.self),
              let handle = make(nil, "apple") else { dlclose(lib); return nil }
        self.library = lib
        self.handle = handle
        self.free = free
        self.stringFree = stringFree
        self.slot = slot
        self.page = page
        self.project = project
    }

    deinit {
        free(handle)
        dlclose(library)
    }

    func read(_ operation: () -> UnsafeMutablePointer<CChar>?) -> JSONValue? {
        guard let data = readData(operation) else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: data)
    }

    func readData(_ operation: () -> UnsafeMutablePointer<CChar>?) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard let pointer = operation() else { return nil }
        defer { stringFree(pointer) }
        return Data(String(cString: pointer).utf8)
    }
}

// MARK: - Composable Slot Lens Registration (`:around`, `:after`, `:replace`)

/// Context passed into a malleable UI slot presenter.
public struct VaporSlotContext: Codable, Equatable, Sendable {
    public let slot: VaporSlotId
    public let task: VaporTask?
    public let forum: ForumSnapshot?
    public let selectedForumThreadId: String?
    public let forumFilter: String

    public init(
        slot: VaporSlotId,
        task: VaporTask? = nil,
        forum: ForumSnapshot? = nil,
        selectedForumThreadId: String? = nil,
        forumFilter: String = ""
    ) {
        self.slot = slot
        self.task = task
        self.forum = forum
        self.selectedForumThreadId = selectedForumThreadId
        self.forumFilter = forumFilter
    }
}

/// A registered UI slot lens (mirrors QuickJS-NG `.ts` slot presenters in `vapor-app-core`).
public struct VaporSlotLens: Sendable {
    public let id: String
    public let pluginId: String
    public let slot: VaporSlotId
    public let advice: VaporSlotAdviceKind
    public let evaluate: @Sendable (VaporSlotContext, VaporViewNode) -> VaporViewNode

    public init(
        id: String,
        pluginId: String,
        slot: VaporSlotId,
        advice: VaporSlotAdviceKind = .around,
        evaluate: @escaping @Sendable (VaporSlotContext, VaporViewNode) -> VaporViewNode
    ) {
        self.id = id
        self.pluginId = pluginId
        self.slot = slot
        self.advice = advice
        self.evaluate = evaluate
    }
}

// MARK: - Canonical `VaporAppCoreBridge`

/// Unified client brain bridge used by `VaporApp` (macOS) and `VaporIOS` (iOS/iPadOS).
///
/// Automatically routes calls to `libvapor_app_core` over C-ABI / UniFFI when linked or bundled,
/// with an identical pure-Foundation engine so Linux CI (`swift:6.0-jammy`) and offline tests
/// run deterministically in `< 1 ms`.
public final class VaporAppCoreBridge: @unchecked Sendable {
    public static let shared = VaporAppCoreBridge()
    // This isolated memory store contains only the bundled Forum presenter. Installing a custom
    // page named "forum" on a paired device must never give it access to private Forum records.
    private static let bundledForum = VaporAppCoreBridge()

    private let lock = NSLock()
    private let nativeSymbols: NativeAppCore?
    #if canImport(VaporCoreBindings)
    let surface: SurfaceCore?
    #endif
    let surfaceLock = NSLock()
    private var sessionCache = SessionProjectionCache()
    private var hasSessionInput = false
    private var customLenses: [VaporSlotLens] = []
    private struct LabelScope: Equatable {
        let list: SessionListRevision
        let host: Data?
        let marks: UUID
        let archived: Bool

        init?(_ state: PoolState, marks: SessionMarks.Lookup, archived: Bool) {
            // Long external IDs can use the ordinary sibling-name lookup.
            if let host = state.selectedHostId, host.utf8.count > 256 { return nil }
            self.list = state.sessionListRevision
            self.host = state.selectedHostId.map { Data($0.utf8) }
            self.marks = marks.revision
            self.archived = archived
        }
    }

    private struct ProjectLabels {
        var scope: LabelScope?
        let names: Set<Data>
        let labels: [String: String]
    }

    private var projectLabelCache: [VaporViewportClass: ProjectLabels] = [:]

    public init(explicitLibraryPath: String? = nil) {
        #if canImport(VaporCoreBindings)
        surface = explicitLibraryPath == nil ? try? SurfaceCore.open(deviceId: "apple", path: nil) : nil
        #endif
        nativeSymbols = explicitLibraryPath.flatMap { NativeAppCore(path: $0) }
    }

    #if canImport(VaporCoreBindings)
    init(surface: SurfaceCore) {
        self.surface = surface
        nativeSymbols = nil
    }
    #endif

    /// True when `libvapor_app_core` C-ABI symbols are linked or dynamically loaded in this process.
    public var isNativeRustCoreLoaded: Bool {
        #if canImport(VaporCoreBindings)
        if surface != nil { return true }
        #endif
        return nativeSymbols != nil
    }

    public func viewportClass(widthPoints: Double) -> VaporViewportClass {
        return VaporViewportClass.resolve(widthPoints: widthPoints)
    }

    /// The Rust project label depends on its sibling names and compact/regular presentation.
    /// Grid and detail can use different widths without reprojecting on every redraw.
    public func labels(for tasks: [TaskRecord], width: Float) -> [String: String] {
        labels(in: nil, width: width) { (tasks, nil) }
    }

    // spec[impl ui.chip.project-label]
    // When only the split changes, skip both the per-row archive lookup and
    // rebuilding the set of sibling names. Never retain the tasks themselves.
    package func labels(for state: PoolState, marks: SessionMarks.Lookup, archived: Bool,
                        width: Float) -> [String: String] {
        let scope = LabelScope(state, marks: marks, archived: archived)
        return labels(in: scope, width: width) {
            Self.projectLabelInput(state, marks: marks, archived: archived)
        }
    }

    // Both filters only remove rows. If neither removed one, the SDK can
    // project the new width from the grid's exact list without diffing it.
    static func projectLabelInput(_ state: PoolState, marks: SessionMarks.Lookup,
                                  archived: Bool) -> (rows: [TaskRecord], revision: SessionListRevision?) {
        let rows = state.filteredTasks.filter { marks.isArchived($0) == archived }
        return rows.count == state.tasks.count ? (state.tasks, state.sessionListRevision) : (rows, nil)
    }

    private func labels(in scope: LabelScope?, width: Float,
                        input: () -> (rows: [TaskRecord], revision: SessionListRevision?)) -> [String: String] {
        let viewport = viewportClass(widthPoints: Double(width))
        return surfaceLock.withLock {
            let cached = projectLabelCache[viewport]
            if let scope, let cached, cached.scope == scope { return cached.labels }
            let (tasks, revision) = input()
            let names = Set(tasks.map { Data($0.project.utf8) })
            guard !names.isEmpty else { return [:] }
            if let cached, cached.names == names {
                if let scope { projectLabelCache[viewport]?.scope = scope }
                return cached.labels
            }
            guard let projected = projectedGroups(tasks, query: "", width: width, revision: revision) else { return [:] }
            if tasks.count <= PoolState.maxTrackedTasks, names.reduce(0, { $0 + $1.count }) <= 1024 * 1024 {
                projectLabelCache[viewport] = ProjectLabels(scope: scope, names: names, labels: projected.projectLabels)
            }
            return projected.projectLabels
        }
    }

    /// Keeps relay host identity and forward-compatible task fields when projecting the Rust row order.
    public func sessionGroups(_ tasks: [TaskRecord], query: String, width: Float = 800) -> TaskGroups {
        groups(tasks, query: query, width: width, revision: nil)
    }

    func sessionGroups(_ source: SessionProjectionSource, query: String, width: Float = 800) -> TaskGroups {
        groups(source.rows, query: query, width: width, revision: source.revision)
    }

    private func groups(_ tasks: [TaskRecord], query: String, width: Float, revision: SessionListRevision?) -> TaskGroups {
        if tasks.isEmpty {
            discardSessionProjections()
            return TaskGroups()
        }
        return surfaceLock.withLock { projectedGroups(tasks, query: query, width: width, revision: revision) }
            ?? TaskPresentation.groups(SessionBrowser.filter(tasks, query: query))
    }

    /// Drop the Swift results and the SDK's last live list and search together.
    public func discardSessionProjections() {
        surfaceLock.withLock { resetSessionProjections() }
    }

    // spec[impl session.grid.identity]
    // An edit to a known row can reuse this projection. A new identity can
    // evict a row at the tracking limit, even while the grid is closed.
    public func reconcileSessionProjections(_ change: SurfaceFrame.Change, update: SurfaceUpdate) {
        if update.needsBaseline || update.loadedSessionList {
            discardSessionProjections()
            return
        }
        switch change {
        case .connecting, .connected, .reconnecting, .stopped, .event(.taskRemoved, _):
            discardSessionProjections()
        case .event(.taskUpdated(let row), let host) where update.confirmedTasks:
            surfaceLock.withLock {
                #if canImport(VaporCoreBindings)
                let key = SessionIdentity.key(host: row.hostId ?? host, id: row.id)
                if sessionCache.contains(key) { return }
                #endif
                resetSessionProjections()
            }
        default: break
        }
    }

    private func resetSessionProjections() {
        sessionCache = SessionProjectionCache()
        projectLabelCache.removeAll()
        clearNativeSessions()
    }

    private func clearNativeSessions() {
        guard hasSessionInput else { return }
        #if canImport(VaporCoreBindings)
        try? surface?.updateTasks(json: "[]")
        surface?.search(query: "")
        surface?.select(id: nil)
        #endif
        hasSessionInput = false
    }

    /// Caller holds surfaceLock through cache lookup, SDK mutation, and publication.
    private func projectedGroups(_ tasks: [TaskRecord], query: String, width: Float, revision: SessionListRevision? = nil) -> TaskGroups? {
        guard isNativeRustCoreLoaded else { return nil }
        #if canImport(VaporCoreBindings)
        if let surface {
            let result = sessionCache.compactGroups(tasks, query: query, width: width, revision: revision) { request in
                let projected = try request.project(surface, query: query, width: width)
                hasSessionInput = true
                return projected
            }
            if let result { return result }
            resetSessionProjections()
        }
        #endif
        let result = sessionCache.groups(tasks, query: query, width: width, revision: revision) { bytes, changed in
            #if canImport(VaporCoreBindings)
            if let surface {
                if changed {
                    try surface.updateTasks(json: String(decoding: bytes, as: UTF8.self))
                    hasSessionInput = true
                }
                surface.search(query: query)
                return try Data(surface.sessions(width: width).utf8)
            }
            #endif
            guard let core = nativeSymbols else { return nil }
            return core.readData { core.project(String(decoding: bytes, as: UTF8.self), query, width) }
        }
        if !sessionCache.retainsInput { clearNativeSessions() }
        return result
    }

    static func groups(from wire: JSONValue?, tasks: [TaskRecord]) -> TaskGroups? {
        guard let wire, let bytes = try? JSONEncoder().encode(wire) else { return nil }
        return try? JSONDecoder().decode(SessionProjection.self, from: bytes).order(tasks)?.groups(tasks)
    }

    // MARK: - Lens Management

    // Swift lenses can read the caller's context. Only reuse a device
    // projection produced without one, on the same runtime and grant set.
    private var lensRevision = UUID()
    package var reusableSlotRuntime: UUID? {
        lock.withLock { customLenses.isEmpty ? lensRevision : nil }
    }

    // Keep the generation on the runtime. A view that was offscreen at
    // install time might never have received the change notification.
    func devicePackageInstalled() {
        lock.withLock { lensRevision = UUID() }
    }

    public func registerLens(_ lens: VaporSlotLens) {
        lock.lock()
        defer { lock.unlock() }
        lensRevision = UUID()
        customLenses.removeAll { $0.id == lens.id }
        customLenses.append(lens)
    }

    public func unregisterLenses(pluginId: String) {
        lock.lock()
        defer { lock.unlock() }
        lensRevision = UUID()
        customLenses.removeAll { $0.pluginId == pluginId }
    }

    public func resetCustomLenses() {
        lock.lock()
        defer { lock.unlock() }
        lensRevision = UUID()
        customLenses.removeAll()
    }

    // MARK: - Built-in Lenses (`@vapor/bonsai-namer` & `@vapor/forum`)

    public static let legacySessionBadgesLens = VaporSlotLens(
        id: "@vapor/bonsai-namer:session.row.badges",
        pluginId: "@vapor/bonsai-namer",
        slot: .sessionRowBadges,
        advice: .after
    ) { context, _ in
        guard let task = context.task,
              let badge = task.facets["session-art"]?["badge"]?.stringValue,
              !badge.isEmpty else {
            return .stack(axis: .horizontal, spacingPt: 4, children: [])
        }
        return .badgePill(text: badge, tone: .neutral)
    }

    private func activeLenses(for slot: VaporSlotId) -> [VaporSlotLens] {
        let builtins: [VaporSlotLens]
        switch slot {
        case .sessionRowBadges:
            builtins = [Self.legacySessionBadgesLens]
        default:
            builtins = []
        }
        lock.lock()
        let extras = customLenses.filter { $0.slot == slot }
        lock.unlock()
        return builtins + extras
    }

    // MARK: - Slot Evaluation

    /// Evaluates a semantic UI slot by composing `:replace`, `:around`, and `:after` lenses
    /// around `.defaultSlot` (Emacs `defadvice` / CLIM presentation semantics).
    public func evaluateSlot(_ context: VaporSlotContext) -> VaporViewNode {
        let bytes = context.slot == .workspacePages ? nil : context.task.flatMap { try? JSONEncoder().encode($0) }
        return evaluateSlot(context, entity: bytes.flatMap { String(data: $0, encoding: .utf8) } ?? "{}")
    }

    /// Keep the input and its encoded form together for a single device read.
    /// Only the fingerprint may outlive that read in the fallback cache.
    package struct SessionSlotInput {
        fileprivate let task: VaporTask
        package let bytes: Data?

        package init(_ task: VaporTask, using encoder: JSONEncoder) {
            self.task = task
            bytes = try? encoder.encode(task)
        }
    }

    package func evaluateTaskSlots(_ slots: [VaporSlotId], input: SessionSlotInput) -> [VaporSlotId: VaporViewNode]? {
        guard !Task.isCancelled else { return nil }
        let requested: [VaporSlotId]
        #if canImport(VaporCoreBindings) && canImport(CryptoKit)
        if let surface, lock.withLock({ customLenses.isEmpty }), surface.usesBundledSessionSlots() {
            // A stock tile and a default slot both resolve to the same live
            // avatar in sessionVisual. Keep unusual and legacy tiles on the
            // presenter path and never skip a custom slot.
            guard slots.contains(.sessionRowLeadingVisual),
                  !Self.usesNativeAvatar(input.task) else { return [:] }
            requested = [.sessionRowLeadingVisual]
        } else {
            requested = slots
        }
        #else
        requested = slots
        #endif
        let entity = input.bytes.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        var row: [VaporSlotId: VaporViewNode] = [:]
        for slot in requested {
            guard !Task.isCancelled else { return nil }
            let node = evaluateSlot(VaporSlotContext(slot: slot, task: input.task), entity: entity)
            if node != .defaultSlot { row[slot] = node }
        }
        return row
    }

    private static func usesNativeAvatar(_ task: VaporTask) -> Bool {
        guard let art = task.facets["session-art"] else { return task.sessionArtIconSha256 == nil }
        guard let digest = art["icon_sha256"]?.stringValue, digest.utf8.count == 64, digest.allSatisfy(\.isHexDigit) else {
            return false
        }
        if let glyph = art["fallback_glyph"], glyph.stringValue.flatMap(admittedGlyph) == nil { return false }
        if let accent = art["accent_hex"], accent.stringValue.flatMap(admittedAccent) == nil { return false }
        return true
    }

    private func evaluateSlot(_ context: VaporSlotContext, entity: String) -> VaporViewNode {
        if context.slot != .workspacePages {
            if let wire = projectSlot(context.slot.rawValue, entity: entity),
               let node = Self.nativeSlot(wire, task: context.task, projecting: context.slot) {
                return applyCustomLenses(to: node, context: context)
            }
        }

        let base: VaporViewNode
        switch context.slot {
        case .workspacePages:
            if let forum = context.forum {
                base = projectForumPage(
                    snapshot: forum,
                    selectedThreadId: context.selectedForumThreadId,
                    filter: context.forumFilter
                )
            } else {
                base = .defaultSlot
            }
        default:
            base = .defaultSlot
        }
        return applyLenses(activeLenses(for: context.slot), base: base, context: context)
    }

    private func projectSlot(_ slot: String, entity: String) -> JSONValue? {
        let base = #"{"kind":"default_slot"}"#
        #if canImport(VaporCoreBindings)
        if let surface, let json = try? surface.evaluateSlot(slot: slot, entityJson: entity, defaultJson: base) {
            if json == base { return .object(["kind": .string("default_slot")]) }
            return try? JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
        }
        #endif
        return nativeSymbols.flatMap { core in core.read { core.slot(core.handle, slot, entity, base) } }
    }

    func workspacePageWire(_ page: String, state: String) -> JSONValue? {
        #if canImport(VaporCoreBindings)
        if let surface, let wire = try? surface.evaluatePage(page: page, stateJson: state), wire.utf8.count <= 262_144 {
            return try? JSONDecoder().decode(JSONValue.self, from: Data(wire.utf8))
        }
        #endif
        guard let core = nativeSymbols else { return nil }
        return core.read { core.page(core.handle, page, state) }
    }

    public static func nativeSlot(_ wire: JSONValue, task: VaporTask?, projecting slot: VaporSlotId? = nil) -> VaporViewNode? {
        // Apply one budget to the entire untrusted tree before constructing SwiftUI views.
        var objectsLeft = 16384
        var nodesLeft = 256
        var commandsLeft = 2048
        var bytesLeft = 128 * 1024
        func accepts(_ value: JSONValue, depth: Int, textLimit: Int = 16_384) -> Bool {
            objectsLeft -= 1
            guard objectsLeft >= 0, depth <= 24 else { return false }
            switch value {
            case .object(let fields):
                if fields["kind"] != nil { nodesLeft -= 1 }
                if fields["op"] != nil { commandsLeft -= 1 }
                guard nodesLeft >= 0, commandsLeft >= 0, fields.count <= 64 else { return false }
                for (key, item) in fields {
                    bytesLeft -= key.utf8.count
                    let html = key == "html" && fields["kind"]?.stringValue == "isolated_web_surface"
                    guard bytesLeft >= 0, accepts(item, depth: depth + 1, textLimit: html ? 32_768 : 16_384) else { return false }
                }
            case .array(let items):
                guard items.count <= 2048 else { return false }
                for item in items where !accepts(item, depth: depth + 1) { return false }
            case .string(let text):
                bytesLeft -= text.utf8.count
                guard bytesLeft >= 0, text.utf8.count <= textLimit else { return false }
            case .double(let number): return number.isFinite
            default: break
            }
            return true
        }
        guard accepts(wire, depth: 0) else { return nil }
        return decodeAdmittedSlot(wire, task: task, deferMark: slot?.drawsSessionAvatar == true)
    }

    private static func admittedGlyph(_ text: String) -> String? {
        text.utf8.count <= 16 && text.count == 1 ? text : nil
    }

    private static func admittedAccent(_ text: String) -> String? {
        [7, 9].contains(text.utf8.count) && text.first == "#" && text.dropFirst().allSatisfy(\.isHexDigit) ? text : nil
    }

    private static func decodeAdmittedSlot(_ wire: JSONValue, task: VaporTask?, deferMark: Bool) -> VaporViewNode? {
        switch wire["kind"]?.stringValue {
        case "default_slot": return .defaultSlot
        case "icon_tile":
            let glyph = wire["fallback_glyph"]?.stringValue
            let accent = wire["accent_hex"]?.stringValue
            let child = wire["child"].flatMap { decodeAdmittedSlot($0, task: task, deferMark: deferMark) }
            let wraps = child == .defaultSlot
            return .iconTile(
                sha256: wire["icon_sha256"]?.stringValue ?? "",
                sizePt: min(128, max(1, wire["size_pt"]?.doubleValue ?? 18)),
                statusMark: wraps && !deferMark ? task.map { TaskPresentation.mark(for: $0) } : nil,
                wrapsDefaultSlot: wraps,
                fallbackGlyph: glyph.flatMap(admittedGlyph),
                accentHex: accent.flatMap(admittedAccent),
                child: wraps && !deferMark ? nil : child
            )
        case "badge_pill": return wire["label"]?.stringValue.map { .badgePill(text: $0) }
        case "status_banner": return wire["message"]?.stringValue.map { .statusBanner(tone: .neutral, title: "", message: $0) }
        case "action_button":
            guard let id = wire["id"]?.stringValue, let label = wire["label"]?.stringValue else { return nil }
            return .actionButton(id: id, label: label)
        case "key_value_card":
            let rows = (wire["rows"]?.arrayValue ?? []).enumerated().compactMap { index, pair -> VaporKeyValueRow? in
                guard let parts = pair.arrayValue, parts.count == 2, let key = parts[0].stringValue, let value = parts[1].stringValue else { return nil }
                return VaporKeyValueRow(id: String(index), label: key, value: value)
            }
            return .keyValueCard(title: wire["title"]?.stringValue, rows: rows)
        case "section_list":
            let sections = (wire["sections"]?.arrayValue ?? []).compactMap { section -> VaporViewSection? in
                guard let id = section["id"]?.stringValue, let title = section["title"]?.stringValue else { return nil }
                let rows = (section["items"]?.arrayValue ?? []).compactMap { row -> VaporViewNode? in
                    guard let label = row["title"]?.stringValue else { return nil }
                    return .statusBanner(tone: .neutral, title: label, message: row["subtitle"]?.stringValue ?? "")
                }
                return VaporViewSection(id: id, title: title, rows: rows)
            }
            return .sectionList(sections: sections)
        case "thread_view":
            guard let id = wire["thread_id"]?.stringValue, let title = wire["title"]?.stringValue else { return nil }
            let thread = ForumThread(id: id, project: task?.project ?? "", title: title, status: wire["status"]?.stringValue ?? "", authorLabel: "", createdAt: 0, updatedAt: 0)
            let posts = (wire["posts"]?.arrayValue ?? []).compactMap { post -> ForumPost? in
                guard let key = post["id"]?.stringValue, let body = post["body"]?.stringValue else { return nil }
                return ForumPost(id: key, threadId: id, project: thread.project, authorLabel: post["author"]?.stringValue ?? "", bodyMd: body,
                                createdAt: UInt64(exactly: post["created_at_secs"]?.doubleValue ?? 0) ?? 0)
            }
            return .threadView(thread: thread, posts: posts)
        case "isolated_web_surface":
            guard let id = wire["plugin_id"]?.stringValue, !id.isEmpty, id.utf8.count <= 256,
                  let title = wire["title"]?.stringValue, !title.isEmpty, title.utf8.count <= 160,
                  let html = wire["html"]?.stringValue, html.utf8.count <= 32_768,
                  let height = wire["height_pt"]?.doubleValue, (64...600).contains(height) else { return nil }
            return .isolatedWebSurface(pluginId: id, title: title, html: html, heightPt: height)
        case "canvas2_d", "canvas2d":
            let commands = (wire["commands"]?.arrayValue ?? []).prefix(2048).compactMap { item -> VaporCanvasCommand? in
                func num(_ name: String) -> Double { min(4096, max(-4096, item[name]?.doubleValue ?? 0)) }
                let color = item["color_hex"]?.stringValue ?? "#f2f2f0"
                switch item["op"]?.stringValue {
                case "clear": return .clear(hexColor: color)
                case "fill_rect", "stroke_rect":
                    let filled = item["op"]?.stringValue == "fill_rect"
                    return .roundedRect(x: num("x"), y: num("y"), width: num("w"), height: num("h"), radius: num("radius"), fillHex: filled ? color : nil, strokeHex: filled ? nil : color)
                case "circle": return .circle(cx: num("cx"), cy: num("cy"), radius: num("r"), fillHex: color, strokeHex: nil, lineWidth: 1)
                case "line": return .line(x1: num("x1"), y1: num("y1"), x2: num("x2"), y2: num("y2"), strokeHex: color, lineWidth: num("width"))
                default: return nil
                }
            }
            return .canvas2D(widthPt: min(2048, max(1, wire["width"]?.doubleValue ?? 1)), heightPt: min(2048, max(1, wire["height"]?.doubleValue ?? 1)), commands: commands)
        case "stack":
            guard let axis = VaporStackAxis(rawValue: wire["axis"]?.stringValue ?? ""), let nodes = wire["children"]?.arrayValue else { return nil }
            return .stack(axis: axis, spacingPt: min(64, max(0, wire["gap_pt"]?.doubleValue ?? 0)),
                          children: nodes.compactMap { decodeAdmittedSlot($0, task: task, deferMark: deferMark) })
        default: return nil
        }
    }

    public func evaluateTaskSlot(_ slot: VaporSlotId, task: VaporTask) -> VaporViewNode {
        evaluateSlot(VaporSlotContext(slot: slot, task: task))
    }

    private func applyCustomLenses(to initial: VaporViewNode, context: VaporSlotContext) -> VaporViewNode {
        lock.lock()
        let extras = customLenses.filter { $0.slot == context.slot }
        lock.unlock()
        guard !extras.isEmpty else { return initial }
        return applyLenses(extras, base: initial, context: context)
    }

    private func applyLenses(
        _ lenses: [VaporSlotLens],
        base: VaporViewNode,
        context: VaporSlotContext
    ) -> VaporViewNode {
        var current = base
        for lens in lenses {
            switch lens.advice {
            case .replace:
                current = lens.evaluate(context, current)
            case .around:
                current = lens.evaluate(context, current)
            case .after:
                let trailing = lens.evaluate(context, current)
                if case .stack(_, _, let children) = trailing, children.isEmpty {
                    continue
                }
                let axis: VaporStackAxis = (context.slot == .sessionDetailBodyCards) ? .vertical : .horizontal
                if case .defaultSlot = current {
                    current = .stack(axis: axis, spacingPt: 6, children: [.defaultSlot, trailing])
                } else if case .stack(let existingAxis, let spacing, var children) = current, existingAxis == axis {
                    children.append(trailing)
                    current = .stack(axis: axis, spacingPt: spacing, children: children)
                } else {
                    current = .stack(axis: axis, spacingPt: 6, children: [current, trailing])
                }
            }
        }
        return current
    }

    // MARK: - `@vapor/forum` Workspace Page Projection

    /// Projects a `ForumSnapshot` into a declarative `VaporViewNode` tree rendered natively on Mac and iOS.
    public func projectForumPage(
        snapshot: ForumSnapshot,
        selectedThreadId: String? = nil,
        filter: String = "",
        canAnswer: Bool = true
    ) -> VaporViewNode {
        // The Field opens the same question without a reply editor.
        // spec[impl field.forum.discussions]
        let questionAction = canAnswer ? "Answer" : "View question"
        let words = SavedForumMatches.words(filter)

        // Questions and decisions belong to the project. Only posts identify a thread.
        if let selectedThreadId,
           let thread = snapshot.threads.first(where: { SessionIdentity.same($0.id, selectedThreadId) }) {
            return .threadView(thread: thread, posts: snapshot.posts(in: thread))
        }
        // Index the snapshot once for filtering and the previews. An imported
        // thread identifier can recur in a different project.
        let indexed = Dictionary(grouping: snapshot.posts) { Data($0.threadId.utf8) }
        func posts(_ thread: ForumThread) -> [ForumPost] {
            snapshot.posts(in: thread, from: indexed[Data(thread.id.utf8)] ?? [])
        }
        // Keep the sorted posts only for this search and this snapshot.
        // With no filter, defer sorting until the page asks for a preview.
        struct Match {
            let thread: ForumThread
            let sortedPosts: [ForumPost]?
        }
        func preview(_ match: Match) -> VaporViewNode {
            .threadView(thread: match.thread, posts: match.sortedPosts ?? posts(match.thread))
        }
        let matchingThreads = snapshot.threads.compactMap { thread -> Match? in
            guard !words.isEmpty else { return Match(thread: thread, sortedPosts: nil) }
            let threadPosts = posts(thread)
            let haystack = ([thread.title, thread.project, thread.authorLabel, thread.status]
                + threadPosts.map(\.bodyMd))
                .joined(separator: "\n")
                .lowercased()
            guard words.allSatisfy({ haystack.contains($0) }) else { return nil }
            return Match(thread: thread, sortedPosts: threadPosts)
        }
        .sorted { lhs, rhs in
            if lhs.thread.updatedAt != rhs.thread.updatedAt { return lhs.thread.updatedAt > rhs.thread.updatedAt }
            return lhs.thread.id < rhs.thread.id
        }

        let state = (try? JSONEncoder().encode(snapshot)).flatMap { String(data: $0, encoding: .utf8) }
        let projectedPage = state.flatMap { Self.bundledForum.workspacePageWire("forum", state: $0) }
        if let wire = projectedPage, let node = Self.nativeSlot(wire, task: nil) {
            guard wire["kind"]?.stringValue == "section_list", let projected = wire["sections"]?.arrayValue else { return node }
            let matches = Dictionary(grouping: matchingThreads) { Data($0.thread.id.utf8) }
            var sections: [VaporViewSection] = []
            for section in projected {
                guard let key = section["id"]?.stringValue, let title = section["title"]?.stringValue else { continue }
                var rows: [VaporViewNode] = []
                for item in section["items"]?.arrayValue ?? [] {
                    guard let id = item["id"]?.stringValue, let name = item["title"]?.stringValue else { continue }
                    let subtitle = item["subtitle"]?.stringValue ?? ""
                    let haystack = (name + " " + subtitle).lowercased()
                    if key == "threads" {
                        guard let candidates = matches[Data(id.utf8)], candidates.count == 1,
                              let match = candidates.first else { continue }
                        rows.append(preview(match))
                    } else if words.allSatisfy({ haystack.contains($0) }) {
                        if key == "open_questions", snapshot.questions.contains(where: { $0.id == id && $0.isUnansweredOwnerQuestion }) {
                            rows.append(.statusBanner(tone: .warn, title: name, message: subtitle, actionLabel: questionAction, actionId: "forum.question." + id))
                        } else if key == "kept_decisions" {
                            rows.append(.forumEntry(title: name, body: subtitle, byline: nil))
                        } else if key == "open_questions" {
                            rows.append(.forumEntry(title: name, body: nil, byline: subtitle))
                        } else {
                            rows.append(.keyValueCard(title: nil, rows: [VaporKeyValueRow(id: id, label: name, value: subtitle, monospace: false)]))
                        }
                    }
                }
                if !rows.isEmpty { sections.append(VaporViewSection(id: key, title: title, rows: rows)) }
            }
            if !sections.isEmpty { return .sectionList(sections: sections) }
        }

        var sections: [VaporViewSection] = []

        let unanswered = snapshot.unansweredOwnerQuestions.filter { q in words.allSatisfy { (q.question + " " + q.project).lowercased().contains($0) } }
        if !unanswered.isEmpty {
            let questionNodes: [VaporViewNode] = unanswered.map { q in
                .statusBanner(
                    tone: .warn,
                    title: "Question · \(q.project)",
                    message: q.question,
                    actionLabel: questionAction,
                    actionId: "forum.question.\(q.id)"
                )
            }
            sections.append(
                VaporViewSection(
                    id: "forum.needs_you",
                    title: unanswered.count > 1 ? "Needs you · \(unanswered.count)" : "Needs you",
                    dotTone: .warn,
                    rows: questionNodes
                )
            )
        }

        let keptDecisions = snapshot.decisions.filter { d in d.status == .kept && words.allSatisfy { (d.title + " " + d.rationale + " " + d.project).lowercased().contains($0) } }
        if !keptDecisions.isEmpty {
            let rows = keptDecisions.prefix(6).map { decision in
                VaporViewNode.forumEntry(title: decision.title, body: decision.rationale, byline: decision.project)
            }
            sections.append(
                VaporViewSection(
                    id: "forum.decisions",
                    title: keptDecisions.count > 1 ? "Kept decisions · \(keptDecisions.count)" : "Kept decisions",
                    dotTone: .ok,
                    rows: rows
                )
            )
        }

        if !matchingThreads.isEmpty {
            let threadNodes = matchingThreads.map(preview)
            sections.append(
                VaporViewSection(
                    id: "forum.threads",
                    title: matchingThreads.count > 1 ? "Threads · \(matchingThreads.count)" : "Threads",
                    dotTone: nil,
                    rows: threadNodes
                )
            )
        }

        if sections.isEmpty {
            return .statusBanner(
                tone: .neutral,
                title: words.isEmpty ? "No discussions yet" : "No matches for “\(filter)”",
                message: words.isEmpty
                    ? "Check here when an agent posts a question or a decision."
                    : "Try a thread title or a word from a post."
            )
        }

        return .sectionList(sections: sections)
    }

    public func workspacePages(
        forum: ForumSnapshot,
        selectedThreadId: String? = nil,
        filter: String = ""
    ) -> [VaporWorkspacePageDescriptor] {
        let root = evaluateSlot(
            VaporSlotContext(
                slot: .workspacePages,
                forum: forum,
                selectedForumThreadId: selectedThreadId,
                forumFilter: filter
            )
        )
        return [
            VaporWorkspacePageDescriptor(
                id: "forum",
                pluginId: "@vapor/forum",
                title: "Forum",
                glyph: "comment-discussion",
                badgeCount: forum.unansweredOwnerQuestions.count,
                rootNode: root
            )
        ]
    }
}
