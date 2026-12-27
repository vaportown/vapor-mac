// Copyright 2026 XTE Industries LLC
// SPDX-License-Identifier: FSL-1.1-MIT

import SwiftUI
import VaporMacCore
import VaporUI

// MARK: - Motion Tokens

/// One motion language for session lists: rows arrive, move between sections and leave on
/// the same spring, so a session's path Queued → Launching → Working reads as one row
/// travelling, never a row vanishing and another popping up.
enum SessionListMotion {
    /// Layout: rows sliding to make room, rows moving between sections.
    static let spring = Animation.spring(response: 0.34, dampingFraction: 0.86)
    /// A state mark changing (Queued → Launching → Working).
    static let markSpring = Animation.spring(response: 0.3, dampingFraction: 0.62)
    /// How long a row stays tinted after its state changes.
    static let flashDuration: Double = 0.9

    /// New rows grow in from the top edge; leaving rows shrink back into it. A row moving to
    /// another section is carried by `matchedGeometryEffect`, and this only crossfades it.
    static var row: AnyTransition {
        .asymmetric(
            insertion: .opacity
                .combined(with: .scale(scale: 0.94, anchor: .top))
                .combined(with: .offset(y: -6)),
            removal: .opacity.combined(with: .scale(scale: 0.96, anchor: .top))
        )
    }

    /// The new mark pops in over the old one.
    static var mark: AnyTransition {
        .asymmetric(
            insertion: .scale(scale: 0.3).combined(with: .opacity),
            removal: .scale(scale: 1.6).combined(with: .opacity)
        )
    }
}

/// A row on a session list: a session the daemon knows, or a prompt still on its way.
enum SessionListItem: Identifiable, Equatable {
    case queued(PendingDispatch)
    case task(TaskRecord, key: String)

    var id: String {
        switch self {
        case .queued(let pending): return pending.id
        case .task(_, let key): return key
        }
    }

    /// What the list animates on: which rows, in what order, in what state.
    var motionSignature: String {
        switch self {
        case .queued(let pending): return "\(pending.id)=\(QueuedDispatchRow.signal(pending))"
        case .task(let task, let key): return "\(key)=\(TaskPresentation.mark(for: task).rawValue)"
        }
    }

}

/// A prompt that needs review has no confirmed session. Keep it near the
/// requests for attention, outside both the Working and Closed counts.
struct SessionListSection: Identifiable {
    let section: TaskSection?
    var items: [SessionListItem]

    var id: String { section?.rawValue ?? "review" }

    var title: String {
        if let section { return TaskPresentation.header(for: section, count: items.count) }
        return items.count > 1 ? "Prompts to review · \(items.count)" : "Prompts to review"
    }

    static func visible(
        _ sections: [TaskSection],
        groups: TaskGroups,
        pending: [PendingDispatch],
        ledger: PendingDispatchLedger
    ) -> [Self] {
        var visible: [Self] = []
        let idle = ledger.isIdle
        for section in sections {
            var items: [SessionListItem] = []
            if section == .working {
                let review = pending.filter(\.isFailed).map(SessionListItem.queued)
                if !review.isEmpty { visible.append(Self(section: nil, items: review)) }
                items = pending.filter { !$0.isFailed }.map(SessionListItem.queued)
            }
            for task in groups.tasks(in: section) where idle || !ledger.hides(task) {
                let key = idle ? task.hostIdentity : ledger.rowKey(for: task)
                items.append(.task(task, key: key))
            }
            if !items.isEmpty { visible.append(Self(section: section, items: items)) }
        }
        return visible
    }
}

// MARK: - Animated State Mark

/// The state mark, popping to its new shape whenever the state changes. Queued spins until
/// the daemon answers; Launching breathes until the agent starts.
struct AnimatedSessionMark: View {
    enum Kind: Equatable {
        case session(TaskMark)
        case queued
        case queueFailed
        /// Sent, and no answer came back: the session may open late.
        case queueUnanswered
    }

    let kind: Kind
    var scale: CGFloat = 1
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            switch kind {
            case .queued:
                QueuedSpinner(size: 11 * scale)
                    .transition(SessionListMotion.mark)
            case .queueFailed:
                VaporGlyphIcon(glyph: .error, size: 12 * scale)
                    .foregroundStyle(VaporTheme.err)
                    .transition(SessionListMotion.mark)
            case .queueUnanswered:
                VaporGlyphIcon(glyph: .history, size: 12 * scale)
                    .foregroundStyle(VaporTheme.warn)
                    .transition(SessionListMotion.mark)
            case .session(let mark):
                Group {
                    if mark == .launching {
                        LaunchingMark(size: 11 * scale)
                    } else {
                        SessionMarkView(mark: mark, scale: scale)
                    }
                }
                .id(mark)
                .transition(SessionListMotion.mark)
            }
        }
        .animation(reduceMotion ? nil : SessionListMotion.markSpring, value: kind)
    }
}

/// An arc chasing round the launching circle: sent, waiting for the daemon.
private struct QueuedSpinner: View {
    let size: CGFloat
    @State private var spinning = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Circle()
                .stroke(VaporTheme.inactiveInk.opacity(0.35), lineWidth: 1.3)
            Circle()
                .trim(from: 0, to: 0.28)
                .stroke(VaporTheme.accent, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                .rotationEffect(.degrees(spinning ? 360 : 0))
        }
        .frame(width: size - 1, height: size - 1)
        .onChange(of: reduceMotion, initial: true) { _, reduced in
            guard !reduced else { spinning = false; return }
            withAnimation(.linear(duration: 0.8).repeatForever(autoreverses: false)) { spinning = true }
        }
        .accessibilityHidden(true)
    }
}

/// The launching circle, breathing while Rex opens the pane.
private struct LaunchingMark: View {
    let size: CGFloat
    @State private var bright = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VaporGlyphIcon(glyph: .stateLaunching, size: size)
            .foregroundStyle(bright ? VaporTheme.rexBlue : VaporTheme.inkMuted)
            .onChange(of: reduceMotion, initial: true) { _, reduced in
                guard !reduced else { bright = false; return }
                withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) { bright = true }
            }
    }
}

// MARK: - State-Change Flash

extension PoolStore {
    // A queued row and the session it becomes share one visit. Closing a
    // surface or connecting again establishes a new baseline for that list.
    func sessionFlashKey(_ row: String, inWindow: Bool) -> String {
        (inWindow ? "window.\(windowToolVisit)." : "menu.\(menuToolVisit).") + row
    }
}

/// The last mark each row was drawn with, by row key. A state change that moves a row to
/// another section rebuilds the row there with fresh view state; this is how the new row
/// knows it just changed and should flash too.
@MainActor
final class RowMarkMemory {
    static let shared = RowMarkMemory()
    private var marks: [String: String] = [:]

    /// Records `mark` for `key` and says whether it differs from the last one seen.
    func update(_ key: String, mark: String) -> Bool {
        let previous = marks.updateValue(mark, forKey: key)
        if marks.count > 512 { marks = [key: mark] }
        return previous != nil && previous != mark
    }
}

// spec[impl ui.motion.reduced]
/// A row can change while the list is moving. Animate the tint on its
/// own layer so each step of the fade can run without laying out the list.
private struct SessionChangeTint: NSViewRepresentable {
    let id: UUID
    let tint: Color

    final class Backdrop: NSView {
        private let fill = CALayer()
        private var current: UUID?

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            setAccessibilityElement(false)
            fill.frame = bounds
            fill.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
            fill.cornerRadius = 6
            fill.cornerCurve = .continuous
            fill.opacity = 0
            layer?.addSublayer(fill)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func show(_ id: UUID, color: CGColor) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            fill.backgroundColor = color
            guard current != id else { return }
            current = id
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.16
            fade.toValue = 0
            fade.duration = SessionListMotion.flashDuration
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            fill.add(fade, forKey: "sessionChange")
        }

        func clear() {
            current = nil
            fill.removeAnimation(forKey: "sessionChange")
        }
    }

    func makeNSView(context: Context) -> Backdrop { Backdrop(frame: .zero) }

    func updateNSView(_ view: Backdrop, context: Context) {
        view.show(id, color: tint.resolve(in: context.environment).cgColor)
    }

    static func dismantleNSView(_ view: Backdrop, coordinator: ()) {
        view.clear()
    }
}

/// Tints a row briefly whenever its state changes, so the eye lands on the row that just
/// moved on, including after it moved to another section. Rows already listed when the
/// list first appears stay still.
struct StateChangeFlash: ViewModifier {
    let key: String?
    let trigger: String
    let current: Bool
    var tint: Color = VaporTheme.accent
    private struct Signal: Equatable {
        let key: String?
        let trigger: String
    }

    private struct Pulse {
        let key: String?
        let id = UUID()
    }

    @State private var pulse: Pulse?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.controlActiveState) private var window

    private var visible: Bool {
        current && !reduceMotion && window != .inactive && contrast != .increased
    }

    func body(content: Content) -> some View {
        content
            .background {
                if let pulse, pulse.key == key, visible {
                    SessionChangeTint(id: pulse.id, tint: tint)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .transition(.identity)
                        .onDisappear {
                            if self.pulse?.id == pulse.id { self.pulse = nil }
                        }
                        .task(id: pulse.id) {
                            try? await Task.sleep(for: .seconds(SessionListMotion.flashDuration))
                            guard !Task.isCancelled, self.pulse?.id == pulse.id else { return }
                            self.pulse = nil
                        }
                }
            }
            .onChange(of: Signal(key: key, trigger: trigger), initial: true) { previous, current in
                // A reused view can show a different session on the next frame.
                // Only a change in that session's own history merits a flash.
                if previous.key != current.key, pulse != nil { pulse = nil }
                let changed = key.map { RowMarkMemory.shared.update($0, mark: trigger) } ?? false
                if visible && (changed || (previous.key == current.key && previous.trigger != current.trigger)) {
                    pulse = Pulse(key: key)
                }
            }
    }
}

extension View {
    /// `key` is the row's list key; pass it so a row that changed section still flashes.
    func flashOnChange(of trigger: String, key: String? = nil, current: Bool = true, tint: Color = VaporTheme.accent) -> some View {
        modifier(StateChangeFlash(key: key, trigger: trigger, current: current, tint: tint))
    }
}

// MARK: - Queued Dispatch Row

/// A prompt on its way: drawn to the same two-line layout as a session row so that, when the
/// daemon answers, only the mark and the second line change. The hover action can
/// check a launch or recover text. Select the row to review the full attempt.
struct QueuedDispatchRow: View {
    let pending: PendingDispatch
    let store: PoolStore
    var verticalPadding: CGFloat = 5.5
    /// Lines the second line may take: one in a list row, more in a taller grid cell.
    var metaLines = 1
    /// Drawn as a grid cell: the row fills the cell and takes its shape and rim.
    var isCell = false
    var tile = false
    var overview = false
    var isSelected = false
    let onEditDraft: () -> Void
    /// A click on the row. Nil leaves the row unclickable.
    var onSelect: (() -> Void)?
    @State private var isHovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// What the row's flash and the list's motion follow.
    nonisolated static func signal(_ pending: PendingDispatch) -> String {
        pending.failureCause?.rawValue ?? "queued"
    }

    /// The matching window limits which sessions Vapor can discover. A timeout
    /// never proves that a request failed.
    static func markKind(_ pending: PendingDispatch) -> AnimatedSessionMark.Kind {
        guard pending.isFailed else { return .queued }
        return pending.recovery == .retry ? .queueFailed : .queueUnanswered
    }

    /// Red for a known failure, amber while the outcome is unknown.
    static func tint(_ pending: PendingDispatch) -> Color {
        pending.recovery == .retry ? VaporTheme.err : VaporTheme.warn
    }

    private var showsActions: Bool { pending.isFailed && isHovering && !isSelected }
    private var inlineAction: VaporAction {
        PendingDispatchActions(pending, connection: store.connectionMode, state: store.state,
                               canEdit: store.canEditFailedDispatch).inline
    }
    private var awaits: Bool { store.awaitsSession(pending) }
    private var tint: Color { Self.tint(pending) }

    /// Sending a prompt in a busy grid should not expand every tile to a card.
    /// The same click opens the full progress or recovery panel.
    @ViewBuilder private var contents: some View {
        if tile {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    AnimatedSessionMark(kind: Self.markKind(pending)).frame(width: 14, height: 15)
                    Text(verbatim: stateLabel).font(VaporFont.regular(10)).lineLimit(overview ? 1 : 2)
                        .foregroundStyle(pending.isFailed ? tint : VaporTheme.inkMuted)
                }
                .frame(height: overview ? 16 : 24, alignment: .leading).opacity(showsActions ? 0 : 1)
                VaporMarkdownPreview(pending.titleSource, size: 11, role: .heading)
                    .lineLimit(overview ? 2 : 3).foregroundStyle(VaporTheme.ink).privacySensitive()
            }
        } else {
            row
        }
    }

    private var row: some View {
        HStack(alignment: .top, spacing: 8) {
            AnimatedSessionMark(kind: Self.markKind(pending))
                .frame(width: 14, height: 15, alignment: .center)

            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    VaporMarkdownPreview(pending.titleSource, size: 12, role: .title,
                                         ink: pending.isFailed ? VaporTheme.inkMuted : VaporTheme.ink)
                        .foregroundStyle(pending.isFailed ? VaporTheme.inkMuted : VaporTheme.ink)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if showsActions {
                        // Match the overlay at its natural width, including the font fallback.
                        Text(verbatim: inlineAction.style.label)
                            .font(VaporFont.regular(11)).padding(.horizontal, 8).fixedSize().hidden()
                    } else {
                        LiveClock(store: store) { now in
                            Text(DurationFormatter.formatElapsed(since: pending.sentAtSecs, nowSecs: now))
                                .font(VaporFont.regular(10.5))
                                .monospacedDigit()
                                .foregroundStyle(VaporTheme.inkSubtle)
                        }
                    }
                }
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    if let provider = pending.route?.choice.provider ?? pending.provider {
                        VaporProviderIcon(provider: provider, size: 10, tint: VaporTheme.providerColor(provider))
                    }
                    LiveClock(store: store) { now in
                        Text(pending.metaLine(nowSecs: now, sessionsListed: store.sessionsCurrent,
                                              candidateListed: store.candidateListed(pending)))
                            .font(VaporFont.regular(10.5))
                            .foregroundStyle(pending.isFailed ? tint : VaporTheme.inkMuted)
                            .lineLimit(metaLines)
                            .truncationMode(.tail)
                            .lineSpacing(1.5)
                            .contentTransition(.opacity)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    var body: some View {
        contents
            .padding(.horizontal, 8)
            .padding(.vertical, verticalPadding)
            .frame(maxWidth: .infinity, maxHeight: isCell ? .infinity : nil, alignment: .topLeading)
            .background(background)
            .contentShape(shape)
            .onTapGesture { onSelect?() }
            .overlay(alignment: .topTrailing) { actions }
            .flashOnChange(of: Self.signal(pending), key: store.sessionFlashKey(pending.id, inWindow: isCell),
                           current: isCell ? store.isMainWindowOpen : store.isPopoverOpen, tint: tint)
            .onHover { isHovering = $0 }
            .animation(reduceMotion ? nil : SessionListMotion.spring, value: pending.phase)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: showsActions)
            .help(helpText)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("\(pending.title), \(stateLabel)")
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : (onSelect == nil ? [] : .isButton))
            .accessibilityAction { onSelect?() }
            .accessibilityIdentifier("vapor.dispatch.pending.\(pending.isFailed ? "failed" : "queued")")
    }

    private var stateLabel: String {
        guard pending.launchID == nil, pending.mayStillStart, pending.failureCause != .unconfirmed else { return pending.stateLabel }
        return awaits ? "No answer yet" : "Launch unconfirmed"
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: isCell ? 8 : 6, style: .continuous)
    }

    private var background: some View {
        let resting = isCell ? VaporTheme.calloutBg : Color.clear
        let plain = isSelected ? VaporTheme.tabActiveBg : (isHovering ? VaporTheme.rowHover : resting)
        return shape.fill(pending.isFailed ? resting : plain)
            .overlay(shape.fill(tint.opacity(pending.isFailed ? (isSelected ? 0.16 : (isHovering ? 0.12 : 0.08)) : 0)))
            .overlay(shape.strokeBorder(isSelected ? VaporTheme.selectionRing : (isCell ? VaporTheme.ruleSubtle : Color.clear),
                                        lineWidth: isSelected ? 1.5 : 0.5))
    }

    @ViewBuilder
    private var actions: some View {
        if showsActions {
            let action = inlineAction
            VaporActionLabel(action, at: .compactToolbar).button {
                guard store.visiblePendingDispatches.contains(pending), action == inlineAction else { return }
                switch action {
                case .checkLaunch:
                    Task { await store.retryDispatch(pending) }
                case .editDraft:
                    onEditDraft()
                default:
                    onSelect?()
                }
            }
            .buttonStyle(VaporActionButtonStyle(variant: .secondary, compact: true))
            .accessibilityIdentifier("vapor.dispatch.pending.\(action.rawValue)")
            .padding(.top, max(2, verticalPadding - 3.5))
            .padding(.trailing, 7)
            .transition(.opacity)
        }
    }

    private var helpText: String {
        var lines = [String(pending.prompt.prefix(400))]
        if pending.isFailed && pending.connection == nil {
            lines.append(PendingDispatchCopy.unknownConnection)
            return lines.joined(separator: "\n")
        }
        if let launchHelp = pending.launchHelp {
            lines.append(launchHelp)
            return lines.joined(separator: "\n")
        }
        if pending.mayStillStart {
            lines.append(store.candidateListed(pending) ? PendingDispatchCopy.mayBeListed
                         : (awaits ? PendingDispatchCopy.mayOpenLate : PendingDispatchCopy.noMatchingSession))
        }
        if let message = pending.failureMessage { lines.append(message) }
        else { lines.append("Sent. Vapor is opening a pane in Rex.") }
        return lines.joined(separator: "\n")
    }
}

/// Sentences the row and the panel share.
enum PendingDispatchCopy {
    static let unknownConnection = "Vapor could not identify the original connection. Check your sessions, then use Edit draft to recover this prompt."
    static let editBlocked = "Send or clear the prompt you are writing to edit this one"
    static let mayOpenLate = "The session may open late. Check Rex before sending again to avoid a second session."
    static let mayBeListed = "A listed session has this prompt. Review it before sending again to avoid a second session."
    /// After `PendingDispatch.lateSessionWindowSecs` with the session list current.
    static let noMatchingSession = "Vapor found no matching session in \(PendingDispatch.lateSessionWindowSecs / 60) minutes. Check Rex before sending again to avoid a second session."
}
